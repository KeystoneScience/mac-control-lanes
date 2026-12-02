import CryptoKit
import Foundation
import MCLContracts

#if arch(arm64)
import AppKit
@preconcurrency import Virtualization

private final class DownloadProgress: NSObject, URLSessionDownloadDelegate {
    let report: @Sendable (String, Double) -> Void
    init(_ report: @escaping @Sendable (String, Double) -> Void) { self.report = report }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData written: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        report("download", Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }
}

@MainActor private final class RetainedSocket {
    let socket: VZVirtioSocketConnection
    init(_ socket: VZVirtioSocketConnection) { self.socket = socket }
}

@MainActor final class VZMacRunner: VMDriver {
    private let vm: VZVirtualMachine
    private let configuration: VZVirtualMachineConfiguration
    private let paths: VMPaths
    private let manifest: VMManifest
    private var console: VMConsoleWindowController?

    init(manifest: VMManifest, paths: VMPaths) throws {
        guard VZVirtualMachine.isSupported else { throw MCLError(code: .unsupported, message: "Virtualization unavailable") }
        guard let model = VZMacHardwareModel(dataRepresentation: try Data(contentsOf: paths.hardware)), model.isSupported,
              let identifier = VZMacMachineIdentifier(dataRepresentation: try Data(contentsOf: paths.identifier)),
              FileManager.default.fileExists(atPath: paths.auxiliary.path), let mac = manifest.networkMAC.flatMap(VZMACAddress.init(string:)) else {
            throw MCLError(code: .setupRequired, message: "Guest platform identity is missing or unsupported")
        }
        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = model; platform.machineIdentifier = identifier
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: paths.auxiliary)
        let config = VZVirtualMachineConfiguration()
        config.platform = platform; config.bootLoader = VZMacOSBootLoader()
        config.cpuCount = manifest.cpuCount; config.memorySize = UInt64(manifest.memoryMiB) << 20
        let display = VZMacGraphicsDeviceConfiguration()
        display.displays = [VZMacGraphicsDisplayConfiguration(widthInPixels: manifest.displayWidth, heightInPixels: manifest.displayHeight, pixelsPerInch: 110)]
        config.graphicsDevices = [display]
        let disk = try VZDiskImageStorageDeviceAttachment(url: paths.disk, readOnly: false)
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: disk)]
        let network = VZVirtioNetworkDeviceConfiguration()
        network.macAddress = mac; network.attachment = VZNATNetworkDeviceAttachment()
        config.networkDevices = [network]; config.socketDevices = [VZVirtioSocketDeviceConfiguration()]
        config.keyboards = [VZMacKeyboardConfiguration()]; config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        try config.validate()
        self.manifest = manifest; self.paths = paths; configuration = config
        vm = VZVirtualMachine(configuration: config, queue: .main)
    }

    static func install(_ manifest: VMManifest, paths: VMPaths, localIPSW: URL?, store: VMManifestStore, lock: VMFileLock,
                        progress: @escaping @Sendable (String, Double) -> Void) async throws {
        let imageURL: URL
        if let localIPSW { imageURL = localIPSW }
        else {
            let latest = try await VZMacOSRestoreImage.latestSupported
            let (url, response) = try await URLSession.shared.download(from: latest.url, delegate: DownloadProgress(progress))
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                try? FileManager.default.removeItem(at: url)
                throw MCLError(code: .setupRequired, message: "Restore image download failed")
            }
            imageURL = url
        }
        defer { if localIPSW == nil { try? FileManager.default.removeItem(at: imageURL) } }
        try Task.checkCancellation()
        let image = try await VZMacOSRestoreImage.image(from: imageURL)
        guard let requirements = image.mostFeaturefulSupportedConfiguration else {
            throw MCLError(code: .unsupported, message: "IPSW is not supported on this host")
        }
        var installed = manifest
        installed.cpuCount = max(manifest.cpuCount, requirements.minimumSupportedCPUCount)
        installed.memoryMiB = max(manifest.memoryMiB, Int((requirements.minimumSupportedMemorySize + 1_048_575) >> 20))
        let version = image.operatingSystemVersion
        installed.macOSVersion = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion) (\(image.buildVersion))"
        installed.networkMAC = VZMACAddress.randomLocallyAdministered().string
        try VMManifestStore.publish(requirements.hardwareModel.dataRepresentation, to: paths.hardware)
        try VMManifestStore.publish(VZMacMachineIdentifier().dataRepresentation, to: paths.identifier)
        _ = try VZMacAuxiliaryStorage(creatingStorageAt: paths.auxiliary, hardwareModel: requirements.hardwareModel, options: [])
        let runner = try VZMacRunner(manifest: installed, paths: paths)
        let installer = VZMacOSInstaller(virtualMachine: runner.vm, restoringFromImageAt: imageURL)
        let installProgress = installer.progress
        let observation = installProgress.observe(\.fractionCompleted, options: [.initial, .new]) { value, _ in progress("install", value.fractionCompleted) }
        defer { observation.invalidate() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                installer.install { continuation.resume(with: $0) }
            }
        } onCancel: { installProgress.cancel() }
        installed.state = .stopped
        try store.save(installed, lock: lock)
    }

    var machineState: VMMachineState {
        switch vm.state { case .stopped: .stopped; case .running: .running; case .paused: .paused; default: .other }
    }
    func start() async throws { try await withCheckedThrowingContinuation { result in vm.start { result.resume(with: $0) } } }
    func pauseInRAM() async throws { try await withCheckedThrowingContinuation { result in vm.pause { result.resume(with: $0) } } }
    func resumeFromRAM() async throws { try await withCheckedThrowingContinuation { result in vm.resume { result.resume(with: $0) } } }
    func validateSaveRestore() throws { try configuration.validateSaveRestoreSupport() }
    private func completion(_ begin: (@escaping (Error?) -> Void) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            begin { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }
    func savePaused(to url: URL) async throws { try await completion { vm.saveMachineStateTo(url: url, completionHandler: $0) } }
    func stopAfterSave() async throws { try await completion { vm.stop(completionHandler: $0) } }
    func restorePaused(from url: URL) async throws { try await completion { vm.restoreMachineStateFrom(url: url, completionHandler: $0) } }
    func gracefulShutdown() async throws {
        if vm.state == .stopped { return }
        try vm.requestStop()
        let end = ContinuousClock.now + .seconds(60)
        while vm.state != .stopped {
            guard ContinuousClock.now < end else { throw MCLError(code: .timeout, message: "Guest did not confirm shutdown; not forcing power off") }
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    func connectGuest() async throws -> VMGuestConnection {
        let current = try JSONDecoder().decode(VMManifest.self, from: Data(contentsOf: paths.manifest))
        guard let encoded = current.pairedGuestPublicKeyBase64, let raw = Data(base64Encoded: encoded),
              let socketDevice = vm.socketDevices.first as? VZVirtioSocketDevice else {
            throw MCLError(code: .setupRequired, message: "Guest has no paired vsock identity")
        }
        let pin = try Curve25519.Signing.PublicKey(rawRepresentation: raw)
        let host = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(contentsOf: paths.hostKey))
        let socket: RetainedSocket = try await withCheckedThrowingContinuation { result in
            socketDevice.connect(toPort: manifest.vsockPort) { result.resume(with: $0.map(RetainedSocket.init)) }
        }
        let stream = try VMStream(taking: dup(socket.socket.fileDescriptor))
        let id = manifest.id
        let channel = try await backgroundIO { try VsockAuthChannel.authenticate(stream: stream, role: .host, laneID: id, identity: host, pinnedPeer: pin) }
        return VMGuestConnection(channel, retaining: socket)
    }

    func probeGuest() async throws -> VMGuestReadiness {
        let connection = try await connectGuest()
        defer { connection.channel.close(); withExtendedLifetime(connection) {} }
        return try await backgroundIO { try VMGuestProtocol.probe(connection.channel) }
    }

    func showConsole(onClose: @escaping @Sendable () -> Void) throws {
        guard console == nil else { throw MCLError(code: .busy, message: "Console already open") }
        let controller = VMConsoleWindowController(vm: vm, label: manifest.label) { [weak self] in self?.console = nil; onClose() }
        console = controller
        NSApplication.shared.setActivationPolicy(.accessory)
        controller.showWindow(nil)
        NSApplication.shared.activate()
    }
}

@MainActor final class VMConsoleWindowController: NSWindowController, NSWindowDelegate {
    private let didClose: @MainActor () -> Void
    init(vm: VZVirtualMachine, label: String, onClose: @escaping @MainActor () -> Void) {
        didClose = onClose
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "\(label) — Operator Console"; window.isReleasedWhenClosed = false
        let view = VZVirtualMachineView(frame: window.contentLayoutRect)
        view.virtualMachine = vm; view.capturesSystemKeys = false; view.automaticallyReconfiguresDisplay = false
        window.contentView = view; window.center()
        super.init(window: window)
        window.delegate = self
    }
    required init?(coder: NSCoder) { nil }
    func windowWillClose(_ notification: Notification) { (window?.contentView as? VZVirtualMachineView)?.virtualMachine = nil; didClose() }
}
#endif

public enum VMProvisioner {
    public static var isSupported: Bool {
        #if arch(arm64)
        VZVirtualMachine.isSupported
        #else
        false
        #endif
    }

    @MainActor public static func create(_ manifest: VMManifest, store: VMManifestStore, localIPSW: URL?,
                                        progress: @escaping @Sendable (String, Double) -> Void) async throws {
        guard isSupported else { throw MCLError(code: .unsupported, message: "Apple silicon virtualization is unavailable") }
        #if arch(arm64)
        let lock = try store.lock(manifest.id)
        try store.create(manifest, lock: lock)
        do { try await VZMacRunner.install(manifest, paths: store.paths(manifest.id), localIPSW: localIPSW, store: store, lock: lock, progress: progress) }
        catch { try? store.delete(manifest.id, lock: lock); throw error }
        #endif
    }
}
