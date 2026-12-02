import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.hid
import ScreenCaptureKit

@MainActor
final class PermissionRequester {
    enum Permission: CaseIterable, Hashable, Identifiable {
        case accessibility
        case screenRecording
        case inputMonitoring
        case eventPosting
        case automation

        var id: Self { self }

        var title: String {
            switch self {
            case .accessibility: "Accessibility"
            case .screenRecording: "Screen Recording"
            case .inputMonitoring: "Input Monitoring"
            case .eventPosting: "Event Posting"
            case .automation: "App Automation"
            }
        }

        var settingsPane: String {
            switch self {
            case .accessibility, .eventPosting: "Privacy_Accessibility"
            case .screenRecording: "Privacy_ScreenCapture"
            case .inputMonitoring: "Privacy_ListenEvent"
            case .automation: "Privacy_Automation"
            }
        }
    }

    enum Status: Equatable {
        case granted
        case notGranted
        case perApp
    }

    struct Snapshot: Equatable {
        let accessibility: Status
        let screenRecording: Status
        let inputMonitoring: Status
        let eventPosting: Status
        let automation: Status

        var requiredRemainingCount: Int {
            [accessibility, screenRecording].filter { $0 != .granted }.count
        }

        var requiredPermissionsGranted: Bool {
            accessibility == .granted && screenRecording == .granted
        }

        var grantedCount: Int {
            [accessibility, screenRecording, inputMonitoring, eventPosting]
                .filter { $0 == .granted }
                .count
        }

        func status(for permission: Permission) -> Status {
            switch permission {
            case .accessibility: accessibility
            case .screenRecording: screenRecording
            case .inputMonitoring: inputMonitoring
            case .eventPosting: eventPosting
            case .automation: automation
            }
        }
    }

    static let shared = PermissionRequester()

    private init() {}

    static func snapshot() -> Snapshot {
        Snapshot(
            accessibility: AXIsProcessTrusted() ? .granted : .notGranted,
            screenRecording: CGPreflightScreenCaptureAccess() ? .granted : .notGranted,
            inputMonitoring: CGPreflightListenEventAccess() ? .granted : .notGranted,
            eventPosting: CGPreflightPostEventAccess() ? .granted : .notGranted,
            automation: .perApp)
    }

    @discardableResult
    func request(_ permission: Permission) -> Bool {
        guard !Self.isTestHarness else { return false }
        switch permission {
        case .accessibility:
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
            startScreenRecordingRegistrationProbe()
        case .inputMonitoring:
            requestInputMonitoring()
        case .eventPosting:
            _ = CGRequestPostEventAccess()
        case .automation:
            break
        }

        // Brief pause lets tccd persist the newly-registered app entry before System Settings renders the pane.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(180))
            _ = self.openSettings(for: permission)
        }
        return true
    }

    @discardableResult
    func openSettings(for permission: Permission) -> Bool {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(permission.settingsPane)") else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    func relaunchApp() {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else { return }

        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", "sleep 0.6 && /usr/bin/open \"$1\"", "--", bundleURL.path]
        try? helper.run()
        NSApp.terminate(nil)
    }

    private func requestInputMonitoring() {
        // Trigger all public macOS HID/listen registration paths so tccd adds the app to Input Monitoring.
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        _ = CGRequestListenEventAccess()

        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [[String: Any]] = [
            [
                kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Keyboard,
            ],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matching as CFArray)
        let opened = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if opened == kIOReturnSuccess {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }

        let keyDownMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        if let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: keyDownMask,
            callback: { _, _, event, _ in Unmanaged.passUnretained(event) },
            userInfo: nil)
        {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
    }

    private static var isTestHarness: Bool {
        CommandLine.arguments.contains("--self-test")
            || ProcessInfo.processInfo.environment["MCL_STATE_DIR"] != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    private func startScreenRecordingRegistrationProbe() {
        let probe = Task { _ = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            probe.cancel()
        }
    }
}
