import AppKit
import Darwin
import Foundation
import MCLContracts
import MCLVirtualization

struct VMCommand: Codable, Sendable {
    let operation: String
    var id: String? = nil
    var mode: String? = nil
    var guestKey: Data? = nil
}

struct VMReply: Codable, Sendable {
    var status: VMStatusSnapshot? = nil
    var vms: [VMStatusSnapshot]? = nil
    var allocation: VMAllocation? = nil
    var error: MCLError? = nil
    var ok: Bool { error == nil }
}

enum SupervisorIPC {
    private static func systemError(_ code: Int32 = errno) -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
    private static func withAddress<T>(_ root: URL, _ use: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        let name = root.appendingPathComponent(".control.sock").path.utf8CString
        var address = sockaddr_un()
        guard name.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw MCLError(code: .invalidRequest, message: "VM root is too long for a private Unix socket") }
        address.sun_family = sa_family_t(AF_UNIX)
        let length = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)! + name.count
        address.sun_len = UInt8(length)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: name.map { UInt8(bitPattern: $0) }) }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { use($0, socklen_t(length)) }
        }
    }

    private static func checkPeer(_ stream: VMStream) throws {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(stream.descriptor, &uid, &gid) == 0, uid == geteuid() else { throw MCLError(code: .unauthorized, message: "Unexpected control-socket owner") }
    }

    static func connect(_ root: URL) throws -> VMStream {
        let stream = try VMStream(taking: socket(AF_UNIX, SOCK_STREAM, 0), timeoutSeconds: 180)
        guard try withAddress(root, { Darwin.connect(stream.descriptor, $0, $1) }) == 0 else { throw systemError() }
        try checkPeer(stream)
        return stream
    }

    static func absent(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSPOSIXErrorDomain && [Int(ECONNREFUSED), Int(ENOENT)].contains(error.code)
    }

    static func send(_ command: VMCommand, over stream: VMStream) throws -> VMReply {
        try stream.writePacket(JSONEncoder().encode(command), limit: 4096)
        return try JSONDecoder().decode(VMReply.self, from: stream.readPacket(limit: 2 << 20))
    }

    private static func relay(_ stream: VMStream, id: String, supervisor: VMSupervisor) async {
        do {
            try await supervisor.withGuestWriteLease(id: id) { channel in
                try stream.writePacket(JSONEncoder().encode(VMReply()), limit: 4096)
                await withCheckedContinuation { finished in
                    let group = DispatchGroup()
                    let queue = DispatchQueue.global(qos: .utility)
                    queue.async(group: group) {
                        defer { channel.close(); stream.invalidate() }
                        do { while true { try channel.sendLine(stream.readPacket(limit: VsockAuthChannel.maxMessageBytes)) } } catch {}
                    }
                    queue.async(group: group) {
                        defer { channel.close(); stream.invalidate() }
                        do { while true { try stream.writePacket(channel.receiveLine(), limit: VsockAuthChannel.maxMessageBytes) } } catch {}
                    }
                    group.notify(queue: queue) { finished.resume() }
                }
            }
        } catch {
            let failure = error as? MCLError ?? MCLError(code: .brokerUnavailable, message: "Guest channel unavailable")
            try? stream.writePacket(JSONEncoder().encode(VMReply(error: failure)), limit: 4096)
        }
    }

    static func handle(_ request: VMCommand, supervisor: VMSupervisor) async -> VMReply {
        do {
            if request.operation == "list" { return VMReply(vms: await supervisor.listVMs()) }
            guard let id = request.id else { throw MCLError(code: .invalidRequest, message: "VM ID required") }
            try VMManifestStore.validateID(id)
            switch request.operation {
            case "status": return VMReply(status: await supervisor.status(id: id), allocation: try? supervisor.store.diskAllocation(id))
            case "start": return VMReply(status: try await supervisor.start(id: id))
            case "stop": return VMReply(status: try await supervisor.stop(id: id, mode: request.mode ?? "suspend"))
            case "login": try await supervisor.login(id: id)
            case "delete": try await supervisor.delete(id: id)
            case "pair":
                guard let pin = request.guestKey, pin.count == 32 else { throw MCLError(code: .invalidRequest, message: "Expected a 32-byte guest public key") }
                try await supervisor.pair(id: id, guestPublicKey: pin)
            default: throw MCLError(code: .invalidRequest, message: "Unknown supervisor command")
            }
            return VMReply()
        } catch { return VMReply(error: error as? MCLError ?? MCLError(code: .internalError, message: error.localizedDescription)) }
    }

    @MainActor static func daemon(store: VMManifestStore) throws {
        let lock = try store.lockDaemon()
        let endpoint = store.root.appendingPathComponent(".control.sock")
        var info = stat()
        if lstat(endpoint.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else { throw MCLError(code: .permissionDenied, message: "Unsafe control socket path") }
            guard unlink(endpoint.path) == 0 else { throw systemError() }
        }
        let listener = try VMStream(taking: socket(AF_UNIX, SOCK_STREAM, 0), timeoutSeconds: 0)
        guard try withAddress(store.root, { Darwin.bind(listener.descriptor, $0, $1) }) == 0 else { throw systemError() }
        defer { unlink(endpoint.path) }
        guard chmod(endpoint.path, 0o600) == 0, listen(listener.descriptor, 16) == 0 else { throw systemError() }
        let supervisor = VMSupervisor(store: store)
        let slots = DispatchSemaphore(value: 8)
        DispatchQueue(label: "lanes.vm.accept").async {
            while true {
                slots.wait()
                let descriptor = accept(listener.descriptor, nil, nil)
                guard descriptor >= 0 else { slots.signal(); if errno == EINTR { continue }; return }
                DispatchQueue.global(qos: .utility).async {
                    do {
                        let stream = try VMStream(taking: descriptor)
                        try checkPeer(stream)
                        let request = try JSONDecoder().decode(VMCommand.self, from: stream.readPacket(limit: 4096))
                        Task {
                            if request.operation == "mcp", let id = request.id {
                                await relay(stream, id: id, supervisor: supervisor); slots.signal(); return
                            }
                            let reply = await handle(request, supervisor: supervisor)
                            DispatchQueue.global(qos: .utility).async {
                                defer { slots.signal() }
                                try? stream.writePacket(JSONEncoder().encode(reply), limit: 2 << 20)
                            }
                        }
                    } catch { slots.signal() }
                }
            }
        }
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        withExtendedLifetime(lock) { application.run() }
    }
}
