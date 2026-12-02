import AppKit
import CoreGraphics
import Darwin
import Foundation
import MCLLockedUse

// MCLLockScreenGuardian — LSUIElement privacy-curtain helper for Locked Computer Use.
//
//   --self-test
//       Prints a JSON capability report and exits 0. Creates no window, starts no event tap and never
//       triggers a TCC prompt (only non-prompting preflight checks are used).
//   --test-curtain [--seconds N] [--capture-probe]
//       Raises the curtain over every display for N seconds (default 3, max 15), exits early on any key or
//       pointer activity, optionally captures one real window beneath it, prints a JSON summary. Never locks.
//   --arm --socket <path> --lease-id <id> --broker-pid <pid> --watchdog-fd <fd>
//         [--expected-team <team>] [--expected-broker-id <id>] [--allow-adhoc [--expected-broker-cdhash <hex>]]
//         [--ignore-broker-synthetic-input]
//       Production lifecycle. Every exit path requests the OS lock first (fail closed).

// MARK: - Output

func emitJSON<Value: Encodable>(_ value: Value) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    guard var data = try? encoder.encode(value) else { return }
    data.append(0x0A)
    try? FileHandle.standardOutput.write(contentsOf: data)
}

func fail(_ message: String, status: Int32 = EX_USAGE) -> Never {
    try? FileHandle.standardError.write(contentsOf: Data("MCLLockScreenGuardian: \(message)\n".utf8))
    exit(status)
}

// MARK: - Arguments

enum Command {
    case selfTest
    case testCurtain(seconds: Int, captureProbe: Bool)
    case arm(ArmConfiguration)
}

func parseArguments(_ arguments: [String]) -> Command {
    var iterator = arguments.makeIterator()
    var flags = Set<String>()
    var values: [String: String] = [:]
    let valued: Set<String> = [
        "--seconds", "--socket", "--lease-id", "--broker-pid", "--watchdog-fd", "--expected-team",
        "--expected-broker-id", "--expected-broker-cdhash",
    ]
    let switches: Set<String> = [
        "--self-test", "--test-curtain", "--capture-probe", "--arm", "--allow-adhoc", "--ignore-broker-synthetic-input",
    ]
    while let argument = iterator.next() {
        if valued.contains(argument) {
            guard let value = iterator.next(), !value.hasPrefix("--") else { fail("\(argument) requires a value") }
            guard values.updateValue(value, forKey: argument) == nil else { fail("\(argument) given more than once") }
        } else if switches.contains(argument) {
            flags.insert(argument)
        } else {
            fail("unknown argument \(argument)")
        }
    }

    let modes = flags.intersection(["--self-test", "--test-curtain", "--arm"])
    guard modes.count == 1, let mode = modes.first else {
        fail("exactly one of --self-test, --test-curtain or --arm is required")
    }
    func reject(_ names: [String], for mode: String) {
        for name in names where flags.contains(name) || values[name] != nil { fail("\(name) is not valid with \(mode)") }
    }
    let armOnly = [
        "--socket", "--lease-id", "--broker-pid", "--watchdog-fd", "--expected-team", "--expected-broker-id",
        "--allow-adhoc", "--expected-broker-cdhash", "--ignore-broker-synthetic-input",
    ]

    switch mode {
    case "--self-test":
        reject(armOnly + ["--seconds", "--capture-probe"], for: mode)
        return .selfTest
    case "--test-curtain":
        reject(armOnly, for: mode)
        var seconds = 3
        if let raw = values["--seconds"] {
            guard let parsed = Int(raw), (1...15).contains(parsed) else { fail("--seconds must be an integer from 1 to 15") }
            seconds = parsed
        }
        return .testCurtain(seconds: seconds, captureProbe: flags.contains("--capture-probe"))
    default:
        reject(["--seconds", "--capture-probe"], for: mode)
        guard let socketPath = values["--socket"], socketPath.hasPrefix("/") else { fail("--socket <absolute path> is required") }
        guard let leaseID = values["--lease-id"], ArmConfiguration.isValidLeaseID(leaseID) else {
            fail("--lease-id must be 1–128 characters of [A-Za-z0-9._-]")
        }
        guard let rawPID = values["--broker-pid"], let brokerPID = pid_t(rawPID), brokerPID > 1 else {
            fail("--broker-pid <pid> is required")
        }
        guard let rawFD = values["--watchdog-fd"], let watchdogFD = Int32(rawFD), watchdogFD > 2 else {
            fail("--watchdog-fd <fd ≥ 3> is required")
        }
        var configuration = ArmConfiguration(
            socketPath: socketPath, leaseID: leaseID, brokerPID: brokerPID, watchdogFD: watchdogFD)
        if let team = values["--expected-team"] { configuration.expectedTeam = team }
        if let identifier = values["--expected-broker-id"] { configuration.expectedBrokerID = identifier }
        configuration.allowAdHoc = flags.contains("--allow-adhoc")
        configuration.ignoreBrokerSyntheticInput = flags.contains("--ignore-broker-synthetic-input")
        if let hex = values["--expected-broker-cdhash"] {
            guard configuration.allowAdHoc else { fail("--expected-broker-cdhash requires --allow-adhoc") }
            guard let hash = decodeHex(hex), hash.count == 20 else { fail("--expected-broker-cdhash must be 40 hex digits") }
            configuration.expectedBrokerCDHash = hash
        }
        return .arm(configuration)
    }
}

func decodeHex(_ text: String) -> Data? {
    let utf8 = Array(text.lowercased().utf8)
    guard utf8.count.isMultiple(of: 2) else { return nil }
    var bytes = [UInt8]()
    bytes.reserveCapacity(utf8.count / 2)
    var index = 0
    while index < utf8.count {
        guard let byte = UInt8(String(decoding: utf8[index..<index + 2], as: UTF8.self), radix: 16) else { return nil }
        bytes.append(byte)
        index += 2
    }
    return Data(bytes)
}

// MARK: - Self test

struct SelfTestReport: Encodable {
    let component = "MCLLockScreenGuardian"
    let status = "ok"
    let screenCount: Int
    let inputMonitoring: Bool
    let screenRecording: Bool
    let sacLockAvailable: Bool
}

/// Resolves (never calls) the private immediate-lock symbol used by `LiveScreenLocker`.
func lockSymbolAvailable() -> Bool {
    let path = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
    guard let handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else { return false }
    defer { dlclose(handle) }
    return dlsym(handle, "SACLockScreenImmediate") != nil
}

func activeDisplayCount() -> Int {
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success else { return 0 }
    return Int(count)
}

// MARK: - Test curtain

@MainActor
final class TestCurtainSession {
    struct Summary: Encodable {
        let displayCount: Int
        let displaysVerified: Bool
        let abortedByInput: Bool
        let abortReason: String?
        let detector: String?
        let durationMs: Int
        let captureProbe: CaptureProbeResult?
        let error: String?

        private enum CodingKeys: String, CodingKey {
            case mode, displayCount, displaysVerified, abortedByInput, abortReason, detector, durationMs, captureProbe, error
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode("test-curtain", forKey: .mode)
            try container.encode(displayCount, forKey: .displayCount)
            try container.encode(displaysVerified, forKey: .displaysVerified)
            try container.encode(abortedByInput, forKey: .abortedByInput)
            try container.encode(abortReason, forKey: .abortReason)
            try container.encode(detector, forKey: .detector)
            try container.encode(durationMs, forKey: .durationMs)
            try container.encode(captureProbe, forKey: .captureProbe)
            try container.encodeIfPresent(error, forKey: .error)
        }
    }

    private static let probeGrace: Duration = .seconds(4)

    private let seconds: Int
    private let runsCaptureProbe: Bool
    private let started = ContinuousClock.now
    private let curtain = CurtainWindows(subtitle: "Curtain test — press any key or move the mouse to end it")
    private var detector: HidDetector?
    private var deadline: Timer?
    private var probeTask: Task<CaptureProbeResult, Never>?
    private var everVerified = false
    private var finished = false
    private var signalSources: [DispatchSourceSignal] = []

    init(seconds: Int, captureProbe: Bool) {
        self.seconds = seconds
        runsCaptureProbe = captureProbe
    }

    func start() {
        for (number, name) in [(SIGTERM, "SIGTERM"), (SIGINT, "SIGINT"), (SIGHUP, "SIGHUP")] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.finish(abortReason: "received \(name)", byInput: false) }
            }
            source.activate()
            signalSources.append(source)
        }
        curtain.onCoverageChange = { [weak self] verified in
            guard let self, verified else { return }
            self.everVerified = true
            self.startProbeIfNeeded()
        }
        do {
            try curtain.raise()
        } catch {
            finish(abortReason: nil, byInput: false, error: String(describing: error))
            return
        }
        let detector = HidDetector(mode: .interactiveTest) { [weak self] reason in
            self?.finish(abortReason: reason, byInput: true)
        }
        self.detector = detector
        _ = detector.arm()
        deadline = Timer.scheduledTimer(withTimeInterval: TimeInterval(seconds), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish(abortReason: nil, byInput: false) }
        }
        if curtain.displaysVerified {
            everVerified = true
            startProbeIfNeeded()
        }
    }

    private func startProbeIfNeeded() {
        guard runsCaptureProbe, probeTask == nil, !finished else { return }
        let startedVerified = curtain.displaysVerified
        let pid = getpid()
        probeTask = Task { @MainActor [weak self] in
            var result = await Task.detached { await CaptureProbe.run(excludingPID: pid) }.value
            // Covered only if the curtain was verified when the capture began and still is now it has finished.
            let stillCovered = self.map { !$0.finished && $0.curtain.displaysVerified } ?? false
            result.curtainRaisedDuringCapture = startedVerified && stillCovered
            return result
        }
    }

    private func finish(abortReason: String?, byInput: Bool, error: String? = nil) {
        guard !finished else { return }
        finished = true
        deadline?.invalidate()
        detector?.stop()
        let displayCount = curtain.coveredDisplayCount
        let verified = everVerified
        curtain.teardown()
        let elapsed = ContinuousClock.now - started
        let durationMs = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        let backend = detector?.lastBackend?.rawValue
        let task = probeTask

        Task { @MainActor in
            var probe: CaptureProbeResult?
            if let task {
                probe = await Self.awaitProbe(task, grace: Self.probeGrace)
            } else if runsCaptureProbe {
                probe = CaptureProbeResult(status: .failed, durationMs: 0, error: "Curtain was never verified; probe not run.")
            }
            emitJSON(Summary(
                displayCount: displayCount, displaysVerified: verified, abortedByInput: byInput, abortReason: abortReason,
                detector: backend, durationMs: durationMs, captureProbe: probe, error: error))
            exit(error == nil ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }

    private static func awaitProbe(_ task: Task<CaptureProbeResult, Never>, grace: Duration) async -> CaptureProbeResult {
        await withTaskGroup(of: CaptureProbeResult?.self) { group in
            group.addTask { await task.value }
            group.addTask {
                try? await Task.sleep(for: grace)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? CaptureProbeResult(status: .failed, durationMs: 0, error: "Capture probe timed out.")
        }
    }
}

// MARK: - App bootstrap

@MainActor
final class GuardianAppDelegate: NSObject, NSApplicationDelegate {
    private let onLaunch: @MainActor () -> Void
    init(onLaunch: @escaping @MainActor () -> Void) { self.onLaunch = onLaunch }
    func applicationDidFinishLaunching(_ notification: Notification) { onLaunch() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@MainActor
func runAccessoryApp(_ onLaunch: @escaping @MainActor () -> Void) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = GuardianAppDelegate(onLaunch: onLaunch)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
    exit(EXIT_SUCCESS)
}

// MARK: - Entry point

// A closed stdout/stderr must never kill the guardian before it has requested the lock.
signal(SIGPIPE, SIG_IGN)

switch parseArguments(Array(CommandLine.arguments.dropFirst())) {
case .selfTest:
    emitJSON(SelfTestReport(
        screenCount: activeDisplayCount(), inputMonitoring: CGPreflightListenEventAccess(),
        screenRecording: CGPreflightScreenCaptureAccess(), sacLockAvailable: lockSymbolAvailable()))
    exit(EXIT_SUCCESS)

case let .testCurtain(seconds, captureProbe):
    let session = TestCurtainSession(seconds: seconds, captureProbe: captureProbe)
    runAccessoryApp { session.start() }

case let .arm(configuration):
    let client = GuardianClient(configuration: configuration)
    runAccessoryApp { client.start() }
}
