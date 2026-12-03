#if MCL_INTEGRATED_TRANSPORTS
import CryptoKit
import Darwin
import Foundation
import MCLContracts
import MCLProtocol
import MCLVirtualization

extension GuestService {
    static let installed = Self { port, open in
        let enrollment = try VMGuestEnrollment.load()
        try await enrollment.serve(port: port) { channel in
            let connection = try await open(enrollment.pinnedHost.rawRepresentation)
            try await serve(channel: channel, connection: connection)
        }
    }

    static func serve(channel: VsockAuthChannel, connection: BrokerConnection) async throws {
        let context = SessionContext(clientID: "enrolled-host", laneID: "desktop", laneKind: .desktop, allowForeground: true, allowClipboard: true)
        let server = MCPStdioServer(context: context, executor: connection)
        do {
            try await withTaskCancellationHandler {
                try await server.run(read: { try await guestIO { try channel.receiveLine() } },
                                     write: { frame in try await guestIO { try channel.sendLine(frame) } })
            } onCancel: { channel.close() }
        } catch { await connection.close(); throw error }
        await connection.close()
    }

    @MainActor static func probeSocketPair(runtime: BrokerRuntime) async throws {
        var descriptors = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.EIO) }
        let hostStream = try VMStream(taking: descriptors[0]), guestStream = try VMStream(taking: descriptors[1])
        let host = Curve25519.Signing.PrivateKey(), guest = Curve25519.Signing.PrivateKey()
        let server = Task {
            let channel = try await guestIO {
                try VsockAuthChannel.authenticate(stream: guestStream, role: .guest, laneID: "fixture", identity: guest, pinnedPeer: host.publicKey)
            }
            defer { channel.close() }
            let connection = try runtime.acceptVerifiedGuestHost(publicKey: host.publicKey.rawRepresentation)
            try? await serve(channel: channel, connection: connection)
        }
        defer { hostStream.invalidate(); guestStream.invalidate(); server.cancel() }
        let ready = try await guestIO {
            let channel = try VsockAuthChannel.authenticate(stream: hostStream, role: .host, laneID: "fixture", identity: host, pinnedPeer: guest.publicKey)
            defer { channel.close() }
            return try VMGuestProtocol.probe(channel)
        }
        try await server.value
        guard ready.session == .unknown, !ready.desktopVerified else { throw MCLError(code: .internalError, message: "Unexpected synthetic guest status.") }
    }
}

private func guestIO<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async { continuation.resume(with: Result(catching: operation)) }
    }
}
#endif
