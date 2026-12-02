import Darwin
import Foundation
import MCLContracts

struct BrokerIssue: Error, CustomStringConvertible {
    let state: String, detail: String, next: String
    var failed = false
    var description: String { "\(detail). \(next)" }

    static func offline(_ detail: String, failed: Bool = false) -> Self {
        Self(state: "broker_not_running", detail: detail, next: "Start Mac Control Lanes and check that MCL_STATE_DIR matches the broker.", failed: failed)
    }

    static func unpaired(_ detail: String, failed: Bool = false) -> Self {
        Self(state: "client_unpaired", detail: detail, next: "Check the paired MCL_CLIENT_ID and private MCL_TOKEN_FILE. If not paired, use Pair a Client… in Mac Control Lanes.", failed: failed)
    }
}

enum SocketRelay {
    static let limit = 4 * 1024 * 1024
    static let block = 32 * 1024

    static func connect(_ path: String) throws -> Int32 {
        guard RuntimePaths.validSocketPath(path) else { throw CLIError("Invalid or too-long Unix socket path") }
        let directory = (path as NSString).deletingLastPathComponent
        if RuntimePaths.metadata(directory) == nil, errno == ENOENT { throw BrokerIssue.offline("Broker socket directory is missing") }
        guard RuntimePaths.privateDirectory(directory) else { throw CLIError("Broker socket directory must be owned by this user, mode 0700 and not a symlink") }
        guard let info = RuntimePaths.metadata(path) else {
            if errno == ENOENT { throw BrokerIssue.offline("Broker socket is missing") }; throw CLIError("Cannot inspect broker socket")
        }
        guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFSOCK else { throw CLIError("Unsafe broker socket: expected a Unix socket owned by this user") }
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8CString.map { UInt8(bitPattern: $0) }) }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CLIError("Could not create broker socket") }
        do {
            var yes: Int32 = 1
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0 else { throw CLIError("Could not configure broker socket") }
            let code = withUnsafePointer(to: &address) { ptr in ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
            if code != 0 {
                let errorCode = errno
                guard [EINPROGRESS, EINTR, EAGAIN].contains(errorCode) else { throw connectionError(errorCode) }
                try wait(fd, Int16(POLLOUT), deadline: ProcessInfo.processInfo.systemUptime + 1)
                var error: Int32 = 0, length = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else { throw CLIError("Cannot inspect broker connection") }
                if error != 0 { throw connectionError(error) }
            }
            var owner: uid_t = 0, group: gid_t = 0
            guard getpeereid(fd, &owner, &group) == 0, owner == geteuid() else { throw CLIError("Cannot verify broker peer identity") }
            return fd
        } catch { close(fd); throw error }
    }

    private static func connectionError(_ code: Int32) -> any Error {
        if code == ECONNREFUSED || code == ENOENT { return BrokerIssue.offline("Broker is not accepting connections", failed: true) }
        return CLIError("Broker connection failed: \(String(cString: strerror(code)))")
    }

    static func withConnection(_ path: String, _ operation: (Int32) throws -> Void) throws {
        let fd = try connect(path); defer { close(fd) }; try operation(fd)
    }

    private static func wait(_ fd: Int32, _ events: Int16, deadline: TimeInterval) throws {
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw CLIError("Broker handshake timed out") }
            var item = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&item, 1, Int32(ceil(remaining * 1000)))
            if result > 0 { return }; if result < 0, errno == EINTR { continue }
            throw CLIError("Broker unavailable or handshake timed out")
        }
    }

    static func pairingFile(_ paths: RuntimePaths) throws -> (client: String, path: String) {
        let client = paths.environment["MCL_CLIENT_ID"] ?? "lanesctl"
        guard client.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.\-]{0,127}/) != nil else { throw CLIError("Invalid MCL_CLIENT_ID") }
        let path = paths.environment["MCL_TOKEN_FILE"] ?? paths.configDir + "/clients/\(client).token"
        return (client, path)
    }

    static func authenticate(_ fd: Int32, lane: String, surface: MCPSurface, paths: RuntimePaths) throws {
        let (client, path) = try pairingFile(paths)
        let tokenFD = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard tokenFD >= 0 else {
            if errno == ENOENT { throw BrokerIssue.unpaired("Missing client pairing file", failed: paths.environment["MCL_TOKEN_FILE"] != nil) }; throw CLIError("Cannot open private client pairing file; check MCL_TOKEN_FILE and permissions")
        }
        defer { close(tokenFD) }
        var info = stat()
        guard fstat(tokenFD, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              (1...4096).contains(info.st_size) else { throw CLIError("Unsafe client pairing file (require user-only regular file)") }
        var bytes = Data()
        while bytes.count <= info.st_size {
            guard let chunk = try readSome(tokenFD, max: Int(info.st_size) + 1 - bytes.count) else { continue }
            if chunk.isEmpty { break }; bytes.append(chunk)
        }
        guard bytes.count == info.st_size, let text = String(bytes: bytes, encoding: .utf8) else { throw CLIError("Invalid pairing file") }
        let token = text.trimmingCharacters(in: .newlines)
        guard (1...1024).contains(token.utf8.count), token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw CLIError("Invalid pairing token format") }
        let hello = try JSONEncoder().encode(["type": "hello", "clientID": client, "token": token, "lane": lane, "surface": surface.rawValue])
        guard hello.count <= 8192 else { throw CLIError("Pairing frame too large") }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        try send(hello, fd, deadline: deadline)
        let ack = try JSONDecoder().decode(JSONValue.self, from: receive(fd, limit: 8192, deadline: deadline))
        if ack["ok"] == .bool(false), ack["error"] == .string("unauthorized") { throw BrokerIssue.unpaired("Broker rejected pairing or lane access", failed: true) }
        guard ack == .object(["ok": .bool(true)]) else { throw CLIError("Invalid broker pairing response") }
    }

    static func ping(_ fd: Int32) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        try send(Data(#"{"jsonrpc":"2.0","id":"doctor","method":"ping"}"#.utf8), fd, deadline: deadline)
        while true {
            let reply = try JSONDecoder().decode(JSONValue.self, from: receive(fd, limit: limit, deadline: deadline))
            if reply["id"] == nil, reply["method"]?.stringValue != nil { continue }
            guard reply["jsonrpc"] == .string("2.0"), reply["id"] == .string("doctor"), reply["result"] == .object([:]), reply["error"] == nil else { throw CLIError("Broker did not acknowledge MCP ping") }; return
        }
    }

    private static func send(_ data: Data, _ fd: Int32, deadline: TimeInterval) throws {
        var message = frame(data)
        while !message.isEmpty { try wait(fd, Int16(POLLOUT), deadline: deadline); try writeSome(&message, to: fd) }
    }

    private static func receive(_ fd: Int32, limit: Int, deadline: TimeInterval) throws -> Data {
        func exact(_ count: Int) throws -> Data {
            var data = Data()
            while data.count < count {
                try wait(fd, Int16(POLLIN), deadline: deadline)
                guard let chunk = try readSome(fd, max: min(block, count - data.count)) else { continue }
                guard !chunk.isEmpty else { throw CLIError("Broker closed the connection") }; data.append(chunk)
            }
            return data
        }
        let size = length(try exact(4)); guard (1...limit).contains(size) else { throw CLIError("Invalid broker frame length") }; return try exact(size)
    }

    static func frame(_ data: Data) -> Data {
        var size = UInt32(data.count).bigEndian
        var frame = withUnsafeBytes(of: &size) { Data($0) }; frame.append(data); return frame
    }

    static func length(_ header: Data) -> Int { header.prefix(4).reduce(0) { ($0 << 8) | Int($1) } }

    static func readSome(_ fd: Int32, max: Int = block) throws -> Data? {
        var data = Data(count: max)
        let count = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        if count < 0, errno == EINTR || errno == EAGAIN { return nil }
        guard count >= 0 else { throw CLIError("Stream read failed") }; data.count = count; return data
    }

    static func writeSome(_ data: inout Data, to fd: Int32, max: Int = block) throws {
        let count = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, min(max, $0.count)) }
        if count < 0, errno == EINTR || errno == EAGAIN { return }
        guard count > 0 else { throw CLIError("Stream closed while writing") }; data.removeFirst(count)
    }

    static func relay(_ fd: Int32) throws {
        var input = Data(), incoming = Data(), toSocket = Data(), toOutput = Data()
        var stdinEOF = false, sentEOF = false, brokerEOF = false, scanned = 0
        var dropping = false, localError: Data?
        func parseError(_ message: String) throws -> Data {
            var line = try WireJSON.data(JSONValue.object(["jsonrpc": .string("2.0"), "id": .null, "error": .object(["code": .int(-32700), "message": .string(message)])])); line.append(10); return line
        }
        while true {
            if toOutput.isEmpty, let error = localError { toOutput = error; localError = nil }
            if toSocket.isEmpty, localError == nil, !input.isEmpty {
                if let end = input.dropFirst(scanned).firstIndex(of: 10) {
                    if !dropping {
                        var payload = input[..<end]; if payload.last == 13 { payload = payload.dropLast() }
                        if payload.count > limit { localError = try parseError("MCP request exceeds 4 MiB") }
                        else if !payload.isEmpty { toSocket = frame(payload) }
                    }
                    input.removeFirst(end - input.startIndex + 1); scanned = 0; dropping = false
                    if toSocket.isEmpty { continue }
                } else if dropping || input.count > limit + (input.last == 13 ? 1 : 0) {
                    if !dropping { localError = try parseError("MCP request exceeds 4 MiB") }; dropping = true; input.removeAll(); scanned = 0; continue
                } else if stdinEOF {
                    localError = try parseError("Unterminated MCP request"); input.removeAll(); scanned = 0; continue
                } else {
                    scanned = input.count
                }
            }
            if stdinEOF, input.isEmpty, toSocket.isEmpty, !sentEOF {
                while shutdown(fd, SHUT_WR) != 0 {
                    if errno == EINTR { continue }; if errno == ENOTCONN { break }; throw CLIError("Could not half-close broker request stream")
                }
                sentEOF = true
            }
            if toOutput.isEmpty, incoming.count >= 4 {
                let size = length(incoming); guard (1...limit).contains(size) else { throw CLIError("Invalid broker frame length; expected 1 byte through 4 MiB") }
                if incoming.count >= size + 4 {
                    let payload = incoming.dropFirst(4).prefix(size)
                    if payload.contains(10) || payload.contains(13) {
                        toOutput = try JSONEncoder().encode(JSONDecoder().decode(JSONValue.self, from: payload))
                    } else { toOutput = Data(payload) }
                    toOutput.append(10); incoming.removeFirst(size + 4)
                }
            }
            if brokerEOF, toOutput.isEmpty {
                guard incoming.isEmpty else { throw CLIError("Truncated broker frame") }
                guard toSocket.isEmpty && input.isEmpty else { throw CLIError("Broker closed with unsent request data") }; return
            }
            let canReadInput = !stdinEOF && !brokerEOF && toSocket.isEmpty && localError == nil
            let socketEvents = (toOutput.isEmpty && !brokerEOF ? POLLIN : 0) | (!toSocket.isEmpty && !brokerEOF ? POLLOUT : 0)
            var watches = [pollfd(fd: canReadInput ? STDIN_FILENO : -1, events: Int16(POLLIN), revents: 0),
                           pollfd(fd: socketEvents == 0 ? -1 : fd, events: Int16(socketEvents), revents: 0),
                           pollfd(fd: toOutput.isEmpty ? -1 : STDOUT_FILENO, events: Int16(POLLOUT), revents: 0)]
            let ready = poll(&watches, 3, -1)
            if ready < 0, errno == EINTR { continue }; guard ready >= 0 else { throw CLIError("Relay poll failed") }
            if watches.contains(where: { $0.revents & Int16(POLLNVAL) != 0 }) { throw CLIError("Invalid stream descriptor") }
            if watches[0].revents != 0, let chunk = try readSome(STDIN_FILENO) { if chunk.isEmpty { stdinEOF = true } else { input.append(chunk) } }
            if toOutput.isEmpty, watches[1].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0, let chunk = try readSome(fd) { if chunk.isEmpty { brokerEOF = true } else { incoming.append(chunk) } }
            if !toSocket.isEmpty, !brokerEOF, watches[1].revents & Int16(POLLOUT | POLLHUP | POLLERR) != 0 { try writeSome(&toSocket, to: fd) }
            if watches[2].revents != 0 { try writeSome(&toOutput, to: STDOUT_FILENO, max: Int(PIPE_BUF)) }
        }
    }
}
