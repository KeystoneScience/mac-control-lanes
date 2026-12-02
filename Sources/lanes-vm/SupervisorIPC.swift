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
    static func connect(_ root: URL) throws -> VMStream {
        try VMControlListener.connect(root: root)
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
            if request.operation == "list" { return VMReply(vms: try await supervisor.listChecked()) }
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
        let supervisor = VMSupervisor(store: store)
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        let sources = terminationSignals {
            Task { @MainActor in
                do {
                    try await supervisor.prepareForTermination()
                    application.stop(nil)
                    if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                                      windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                        application.postEvent(event, atStart: true)
                    }
                } catch { FileHandle.standardError.write(Data("Supervisor remains active: \((error as? MCLError)?.message ?? error.localizedDescription)\n".utf8)) }
            }
        }
        defer { for source in sources { source.cancel() } }
        let control = try VMControlListener(store: store)
        let listener = control.stream
        let slots = DispatchSemaphore(value: 8)
        DispatchQueue(label: "lanes.vm.accept").async {
            while true {
                slots.wait()
                let descriptor = accept(listener.descriptor, nil, nil)
                guard descriptor >= 0 else { let code = errno; slots.signal(); if code == EINTR || code == ECONNABORTED { continue }; return }
                DispatchQueue.global(qos: .utility).async {
                    do {
                        let stream = try VMStream(taking: descriptor)
                        try VMControlListener.checkPeer(stream)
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
        withExtendedLifetime(control) { application.run() }
    }

    static func terminationSignals(_ onSignal: @escaping @Sendable () -> Void) -> [any DispatchSourceSignal] {
        let registered = DispatchGroup()
        let sources = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInitiated))
            registered.enter()
            source.setRegistrationHandler { @Sendable in registered.leave() }
            source.setEventHandler(handler: onSignal)
            source.resume(); return source
        }
        registered.wait()
        return sources
    }
}
