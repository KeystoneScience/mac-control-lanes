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

private final class QueuedMachine: @unchecked Sendable {
    let queue: DispatchQueue
    private let vm: VZVirtualMachine
    private let configuration: VZVirtualMachineConfiguration
    private var sockets: [UUID: VZVirtioSocketConnection] = [:]

    init(manifest: VMManifest, paths: VMPaths) throws {
        let queue = DispatchQueue(label: "lanes.vm.machine.\(manifest.id)")
        self.queue = queue
        (vm, configuration) = try queue.sync {
            let config = try Self.configuration(manifest: manifest, paths: paths)
            return (VZVirtualMachine(configuration: config, queue: queue), config)
        }
    }

    private static func configuration(manifest: VMManifest, paths: VMPaths) throws -> VZVirtualMachineConfiguration {
        try manifest.validate()
        guard VZVirtualMachine.isSupported else { throw MCLError(code: .unsupported, message: "Virtualization unavailable") }
        guard let model = VZMacHardwareModel(dataRepresentation: try VMManifestStore.privateData(paths.hardware, limit: 1 << 20)), model.isSupported,
              let identifier = VZMacMachineIdentifier(dataRepresentation: try VMManifestStore.privateData(paths.identifier, limit: 1 << 20)),
              let mac = manifest.networkMAC.flatMap(VZMACAddress.init(string:)) else {
            throw MCLError(code: .setupRequired, message: "Guest platform identity is missing or unsupported")
        }
        for url in [paths.auxiliary, paths.disk] {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
                throw MCLError(code: .permissionDenied, message: "Invalid VM backing file: \(url.lastPathComponent)")
            }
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
        return config
    }

    func perform<Value: Sendable>(_ body: @escaping @Sendable (VZVirtualMachine, @escaping @Sendable (Result<Value, Error>) -> Void) throws -> Void) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { try body(self.vm) { result in
                    dispatchPrecondition(condition: .onQueue(self.queue))
                    continuation.resume(with: result)
                } } catch { continuation.resume(throwing: error) }
            }
        }
    }

    func state() -> VMMachineState {
        queue.sync {
            switch vm.state { case .stopped: .stopped; case .running: .running; case .paused: .paused; default: .other }
        }
    }

    func validateSaveRestore() throws { try queue.sync { try configuration.validateSaveRestoreSupport() } }

    func connect(port: UInt32) async throws -> VMStream {
        try await perform { vm, finish in
            guard let device = vm.socketDevices.first as? VZVirtioSocketDevice else {
                throw MCLError(code: .setupRequired, message: "No guest vsock device")
            }
            device.connect(toPort: port) { result in
                dispatchPrecondition(condition: .onQueue(self.queue))
                finish(Result {
                    let socket = try result.get(), id = UUID()
                    let stream = try VMStream(taking: fcntl(socket.fileDescriptor, F_DUPFD_CLOEXEC, 0), onRelease: {
                        self.queue.async { self.sockets[id] = nil }
                    })
                    self.sockets[id] = socket
                    return stream
                })
            }
        }
    }

    func install(image: URL, progress: @escaping @Sendable (String, Double) -> Void) async throws {
        let job = InstallJob(queue: queue)
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await perform { vm, finish in job.begin(vm: vm, image: image, progress: progress, finish: finish) }
        } onCancel: { job.cancel() }
    }

    @MainActor func attach(to view: VZVirtualMachineView) {
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            view.adaptor = queue.sync { VZVirtualMachineViewAdaptor(virtualMachine: vm) }
            return
        }
        #endif
        view.virtualMachine = vm
    }
}

private final class InstallJob: @unchecked Sendable {
    private let queue: DispatchQueue
    private var cancelled = false
    private var installer: VZMacOSInstaller?
    private var observation: NSKeyValueObservation?

    init(queue: DispatchQueue) { self.queue = queue }

    func cancel() {
        queue.async { self.cancelled = true; self.installer?.progress.cancel() }
    }

    func begin(vm: VZVirtualMachine, image: URL, progress: @escaping @Sendable (String, Double) -> Void,
               finish: @escaping @Sendable (Result<Void, Error>) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !cancelled else { finish(.failure(CancellationError())); return }
        let installer = VZMacOSInstaller(virtualMachine: vm, restoringFromImageAt: image)
        self.installer = installer
        observation = installer.progress.observe(\.fractionCompleted, options: [.initial, .new]) { value, _ in
            progress("install", value.fractionCompleted)
        }
        installer.install { result in
            dispatchPrecondition(condition: .onQueue(self.queue))
            self.observation?.invalidate(); self.observation = nil; self.installer = nil
            finish(result)
        }
    }
}

@MainActor final class VZMacRunner: VMDriver {
    private let machine: QueuedMachine
    private let paths: VMPaths
    private let manifest: VMManifest
    private var console: VMConsoleWindowController?

    init(manifest: VMManifest, paths: VMPaths) throws {
        self.manifest = manifest; self.paths = paths
        machine = try QueuedMachine(manifest: manifest, paths: paths)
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
        try await runner.machine.install(image: imageURL, progress: progress)
        installed.state = .stopped
        try store.save(installed, lock: lock)
    }

    var machineState: VMMachineState { machine.state() }
    func start() async throws { try await machine.perform { $0.start(completionHandler: $1) } }
    func pauseInRAM() async throws { try await machine.perform { $0.pause(completionHandler: $1) } }
    func resumeFromRAM() async throws { try await machine.perform { $0.resume(completionHandler: $1) } }
    func validateSaveRestore() throws { try machine.validateSaveRestore() }
    private func completion(_ begin: @escaping @Sendable (VZVirtualMachine, @escaping (Error?) -> Void) -> Void) async throws {
        try await machine.perform { vm, finish in begin(vm) { error in finish(error.map { .failure($0) } ?? .success(())) } }
    }
    func savePaused(to url: URL) async throws { try await completion { $0.saveMachineStateTo(url: url, completionHandler: $1) } }
    func stopAfterSave() async throws { try await completion { $0.stop(completionHandler: $1) } }
    func restorePaused(from url: URL) async throws { try await completion { $0.restoreMachineStateFrom(url: url, completionHandler: $1) } }
    func gracefulShutdown() async throws {
        try await machine.perform { vm, finish in
            if vm.state != .stopped && vm.state != .stopping { try vm.requestStop() }
            finish(.success(()))
        }
        let end = ContinuousClock.now + .seconds(60)
        while machineState != .stopped {
            guard ContinuousClock.now < end else { throw MCLError(code: .timeout, message: "Guest did not confirm shutdown; not forcing power off") }
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    func connectGuest() async throws -> VMGuestConnection {
        let current = try VMManifestStore.load(manifest.id, paths: paths)
        guard let encoded = current.pairedGuestPublicKeyBase64, let raw = Data(base64Encoded: encoded) else {
            throw MCLError(code: .setupRequired, message: "Guest has no paired vsock identity")
        }
        let pin = try Curve25519.Signing.PublicKey(rawRepresentation: raw)
        let host = try Curve25519.Signing.PrivateKey(rawRepresentation: VMManifestStore.privateData(paths.hostKey, limit: 32))
        let stream = try await machine.connect(port: manifest.vsockPort)
        let id = manifest.id
        let channel = try await backgroundIO { try VsockAuthChannel.authenticate(stream: stream, role: .host, laneID: id, identity: host, pinnedPeer: pin) }
        return VMGuestConnection(channel)
    }

    func probeGuest() async throws -> VMGuestReadiness {
        let connection = try await connectGuest()
        defer { connection.channel.close(); withExtendedLifetime(connection) {} }
        return try await backgroundIO { try VMGuestProtocol.probe(connection.channel) }
    }

    func showConsole(onClose: @escaping @Sendable () -> Void) throws {
        guard console == nil else { throw MCLError(code: .busy, message: "Console already open") }
        let controller = VMConsoleWindowController(machine: machine, label: manifest.label) { [weak self] in self?.console = nil; onClose() }
        console = controller
        NSApplication.shared.setActivationPolicy(.accessory)
        controller.showWindow(nil)
        NSApplication.shared.activate()
    }

    func closeConsole() { console?.close() }
}

@MainActor private final class VMConsoleWindowController: NSWindowController, NSWindowDelegate {
    private let didClose: @MainActor () -> Void
    init(machine: QueuedMachine, label: String, onClose: @escaping @MainActor () -> Void) {
        didClose = onClose
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "\(label) — Operator Console"; window.isReleasedWhenClosed = false
        let view = VZVirtualMachineView(frame: window.contentLayoutRect)
        view.capturesSystemKeys = false; view.automaticallyReconfiguresDisplay = false; machine.attach(to: view)
        window.contentView = view; window.center()
        super.init(window: window)
        window.delegate = self
    }
    required init?(coder: NSCoder) { nil }
    func windowWillClose(_ notification: Notification) {
        if let view = window?.contentView as? VZVirtualMachineView {
            #if compiler(>=6.4)
            if #available(macOS 27, *) { view.adaptor = nil }
            #endif
            view.virtualMachine = nil
        }
        didClose()
    }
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
        try manifest.validate()
        guard manifest.cpuCount <= VZVirtualMachineConfiguration.maximumAllowedCPUCount,
              UInt64(manifest.memoryMiB) << 20 <= VZVirtualMachineConfiguration.maximumAllowedMemorySize else {
            throw MCLError(code: .invalidRequest, message: "Requested CPU or memory exceeds the host's VM limits")
        }
        guard localIPSW?.isFileURL != false else { throw MCLError(code: .invalidRequest, message: "Expected a local IPSW file") }
        let lock = try store.lock(manifest.id)
        try store.create(manifest, lock: lock)
        do { try await VZMacRunner.install(manifest, paths: store.paths(manifest.id), localIPSW: localIPSW, store: store, lock: lock, progress: progress) }
        catch { try? store.delete(manifest.id, lock: lock); throw error }
        #endif
    }
}
