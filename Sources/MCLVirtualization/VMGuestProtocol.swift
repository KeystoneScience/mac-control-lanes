import CryptoKit
import Darwin
import Foundation
import MCLContracts

public enum VMGuestProtocol {
    public static func probe(_ channel: VsockAuthChannel) throws -> VMGuestReadiness {
        func send(_ value: [String: JSONValue]) throws {
            try channel.sendLine(JSONEncoder().encode(value) + Data([10]))
        }
        func result(_ id: Int64) throws -> JSONValue {
            for _ in 0..<8 {
                let reply = try JSONDecoder().decode(JSONValue.self, from: channel.receiveLine())
                if reply["id"] == nil, reply["method"] != nil { continue }
                guard reply["id"] == .int(id), let value = reply["result"] else {
                    throw MCLError(code: .setupRequired, message: "Guest MCP probe failed")
                }
                return value
            }
            throw MCLError(code: .timeout, message: "Guest did not answer the probe")
        }
        try send(["jsonrpc": .string("2.0"), "id": .int(1), "method": .string("initialize"), "params": .object([
            "protocolVersion": .string(MCLConstants.mcpProtocolVersion), "capabilities": .object([:]),
            "clientInfo": .object(["name": .string("lanes-vm"), "version": .string("1")])])])
        guard try result(1)["protocolVersion"] == .string(MCLConstants.mcpProtocolVersion) else {
            throw MCLError(code: .unsupported, message: "Incompatible guest MCP version")
        }
        try send(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")])
        try send(["jsonrpc": .string("2.0"), "id": .int(2), "method": .string("tools/call"),
                  "params": .object(["name": .string("status"), "arguments": .object([:])])])
        let status = try result(2)
        guard status["isError"] != .bool(true), let report = status["structuredContent"],
              let raw = report["sessionState"]?.stringValue, let state = GUISessionState(rawValue: raw),
              status["content"]?.arrayValue?.contains(where: { $0["text"]?.stringValue == "guest · \(raw)" }) == true else {
            throw MCLError(code: .setupRequired, message: "Guest-role desktop broker status unavailable")
        }
        return .init(session: state, desktopVerified: state == .active && report["permissions"]?["accessibility"] == .string("granted") && report["permissions"]?["screenRecording"] == .string("granted"))
    }
}

public struct VMGuestEnrollment: Sendable {
    public let id: String
    public let identity: Curve25519.Signing.PrivateKey
    public let pinnedHost: Curve25519.Signing.PublicKey

    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/mac-control-lanes/guest", isDirectory: true)
    }

    public static func enroll(id: String, hostPublicKey: Data, root: URL = directory) throws -> URL {
        try VMManifestStore.validateID(id)
        let host = try Curve25519.Signing.PublicKey(rawRepresentation: hostPublicKey)
        let store = try VMManifestStore(root: root)
        let lock = try store.lockDaemon()
        return try withExtendedLifetime(lock) {
            let file = root.appendingPathComponent("enrollment.json")
            let key: Curve25519.Signing.PrivateKey
            if FileManager.default.fileExists(atPath: file.path) {
                let existing = try load(root: root)
                guard existing.id == id, existing.pinnedHost.rawRepresentation == host.rawRepresentation else {
                    throw MCLError(code: .unauthorized, message: "Guest already enrolled to a different host/lane")
                }
                key = existing.identity
            } else {
                key = Curve25519.Signing.PrivateKey()
                try VMManifestStore.publish(JSONEncoder().encode(Record(id: id, identity: key.rawRepresentation, host: host.rawRepresentation)), to: file)
            }
            let export = root.appendingPathComponent("guest-public.key")
            try VMManifestStore.publish(key.publicKey.rawRepresentation, to: export)
            return export
        }
    }

    private struct Record: Codable { let id: String; let identity: Data; let host: Data }
    public static func load(root: URL = directory) throws -> Self {
        try VMManifestStore.requireDirectory(root)
        let url = root.appendingPathComponent("enrollment.json")
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw MCLError(code: .setupRequired, message: "Guest enrollment is missing") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
              info.st_uid == geteuid(), info.st_size > 0, info.st_size <= 4096 else {
            throw MCLError(code: .permissionDenied, message: "Unsafe guest enrollment file")
        }
        let record = try JSONDecoder().decode(Record.self, from: file.readToEnd() ?? Data())
        try VMManifestStore.validateID(record.id)
        return Self(id: record.id, identity: try .init(rawRepresentation: record.identity), pinnedHost: try .init(rawRepresentation: record.host))
    }

    public func serve(port: UInt32 = 5120, session: @escaping @Sendable (VsockAuthChannel) async throws -> Void) async throws {
        let listener = try GuestVsockListener(port: port)
        while !Task.isCancelled {
            let channel: VsockAuthChannel
            do { channel = try await backgroundIO { try listener.accept(laneID: id, identity: identity, pinnedHost: pinnedHost, timeoutMilliseconds: 500) } }
            catch { try Task.checkCancellation(); try await Task.sleep(for: .milliseconds(100)); continue }
            do { try await withTaskCancellationHandler { try await session(channel) } onCancel: { channel.close() } }
            catch { channel.close() }
            channel.close()
        }
    }
}
