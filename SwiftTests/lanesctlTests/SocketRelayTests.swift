import Darwin
import Foundation
import MCLContracts
import Testing

private struct BrokerFixture {
    let path: String, listener: Int32
    init(root: URL) throws {
        let path = root.appendingPathComponent("broker.sock").path
        self.path = path
        var address = sockaddr_un(); address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size); address.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw TestFailure("test socket too long") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0); guard fd >= 0 else { throw TestFailure("socket") }
        let code = withUnsafePointer(to: &address) { ptr in ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard code == 0, listen(fd, 1) == 0 else { close(fd); throw TestFailure("listen") }; listener = fd
    }

    func acceptClient() throws -> FileHandle {
        var item = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&item, 1, 3000) > 0 else { throw TestFailure("no client") }
        let fd = accept(listener, nil, nil); guard fd >= 0 else { throw TestFailure("accept") }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func readFrame(_ handle: FileHandle) throws -> Data {
        func exact(_ count: Int) throws -> Data {
            var result = Data(); while result.count < count {
                guard let data = try handle.read(upToCount: count - result.count), !data.isEmpty else { throw TestFailure("short frame") }; result.append(data)
            }; return result
        }
        let size = try exact(4).reduce(0) { $0 * 256 + Int($1) }; guard (1...4_194_304).contains(size) else { throw TestFailure("bad frame size") }; return try exact(size)
    }

    func frame(_ string: String) -> Data {
        let data = Data(string.utf8); var count = UInt32(data.count).bigEndian
        return withUnsafeBytes(of: &count) { Data($0) } + data
    }
}

@Suite("lanesctl authenticated IPC") struct SocketRelayTests {
    @Test func pipedSingleRequestDrainsSlowBrokerAfterHalfClose() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let broker = try BrokerFixture(root: harness.root); defer { close(broker.listener) }
        let token = try harness.file("pairing", "test-only"), input = Pipe()
        let child = try harness.start(["mcp", "--lane", "desktop", "--socket", broker.path], env: ["MCL_TOKEN_FILE": token.path], inputPipe: input)
        defer { if child.process.isRunning { child.process.terminate() } }
        let request = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
        try input.fileHandleForWriting.write(contentsOf: Data((request + "\n").utf8)); try input.fileHandleForWriting.close()
        let peer = try broker.acceptClient(); defer { try? peer.close() }; _ = try broker.readFrame(peer)
        try peer.write(contentsOf: broker.frame(#"{"ok":true}"#)); #expect(try broker.readFrame(peer) == Data(request.utf8))
        var byte: UInt8 = 0; try #require(read(peer.fileDescriptor, &byte, 1) == 0)
        Thread.sleep(forTimeInterval: 3.25)
        try #require(child.process.isRunning)
        let reply = #"{"jsonrpc":"2.0","id":1,"result":{}}"#
        try peer.write(contentsOf: broker.frame(reply)); _ = shutdown(peer.fileDescriptor, SHUT_WR)
        let result = try child.finish(); #expect(result.code == 0); #expect(result.out == reply + "\n")
    }

    @Test func blockedStdoutDoesNotBlockRequests() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }; let broker = try BrokerFixture(root: harness.root); defer { close(broker.listener) }
        let token = try harness.file("pairing", "test-only"), input = Pipe(), output = Pipe()
        let child = try harness.start(["mcp", "--lane", "desktop", "--socket", broker.path], env: ["MCL_TOKEN_FILE": token.path], inputPipe: input, outputPipe: output)
        defer { if child.process.isRunning { child.process.terminate() } }; try output.fileHandleForWriting.close()
        let peer = try broker.acceptClient(); defer { try? peer.close() }; _ = try broker.readFrame(peer)
        let reply = "\"" + String(repeating: "x", count: 128 * 1024) + "\""
        try peer.write(contentsOf: broker.frame(#"{"ok":true}"#) + broker.frame(reply))
        var readable = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        try #require(poll(&readable, 1, 3000) > 0)
        try input.fileHandleForWriting.write(contentsOf: Data("{}\n".utf8)); try input.fileHandleForWriting.close()
        #expect(try broker.readFrame(peer) == Data("{}".utf8)); _ = shutdown(peer.fileDescriptor, SHUT_WR)
        #expect(try output.fileHandleForReading.readToEnd() == Data((reply + "\n").utf8)); #expect(try child.finish().code == 0)
    }

    @Test(arguments: ["oversize-input", "unterminated-input", "oversize-output", "truncated-output", "max-input"])
    func frameBoundaries(_ kind: String) throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }; let broker = try BrokerFixture(root: harness.root); defer { close(broker.listener) }
        let token = try harness.file("pairing", "test-only"), limit = 4 * 1024 * 1024
        let input: String
        switch kind {
        case "max-input": input = String(repeating: "x", count: limit) + "\r\n"
        case "oversize-input": input = String(repeating: "x", count: limit + 40_000) + "\n{}\n"
        case "unterminated-input": input = "{}\n{}"
        default: input = ""
        }
        let child = try harness.start(["mcp", "--lane", "desktop", "--socket", broker.path], input: input, env: ["MCL_TOKEN_FILE": token.path]); defer { if child.process.isRunning { child.process.terminate() } }
        let peer = try broker.acceptClient(); defer { try? peer.close() }; _ = try broker.readFrame(peer); try peer.write(contentsOf: broker.frame(#"{"ok":true}"#))
        if kind == "max-input" { #expect(try broker.readFrame(peer) == Data(repeating: 120, count: limit)) }
        if kind == "oversize-output" { try peer.write(contentsOf: Data([0, 64, 0, 1])) }
        if kind == "truncated-output" { try peer.write(contentsOf: Data([0, 0, 0, 4, 123])) }
        if kind == "oversize-input" || kind == "unterminated-input" {
            #expect(try broker.readFrame(peer) == Data("{}".utf8)); var byte: UInt8 = 0; #expect(read(peer.fileDescriptor, &byte, 1) == 0)
            try peer.write(contentsOf: broker.frame(#"{"id":1,"result":{}}"#))
        }
        _ = shutdown(peer.fileDescriptor, SHUT_WR)
        let result = try child.finish()
        if kind == "max-input" { #expect(result.code == 0); #expect(result.out.isEmpty) }
        else if kind.hasSuffix("input") {
            let lines = try result.lines(); #expect(result.code == 0); #expect(lines.count == 2); #expect(lines.contains { $0["error"]?["code"] == .int(-32700) }); #expect(lines.contains { $0["id"] == .int(1) })
        } else { #expect(result.out.isEmpty); #expect(result.code != 0); #expect(result.err.contains(kind == "truncated-output" ? "Truncated" : "4 MiB")) }
    }
    @Test func framedDuplexPreservesBytesAndDrainsEOF() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }
        let broker = try BrokerFixture(root: harness.root); defer { close(broker.listener) }
        let tokenURL = try harness.file("pairing", "synthetic-test-only\n")
        let request = #"{"jsonrpc":"2.0", "id":1, "method":"ping"}"#, reply = #"{"jsonrpc":"2.0", "id":1, "result":{}}"#, notice = #"{"jsonrpc":"2.0","method":"notifications/message"}"#
        let process = try harness.start(["mcp", "--lane", "desktop", "--socket", broker.path], input: request + "\r\n" + request + "\n", env: ["MCL_TOKEN_FILE": tokenURL.path, "MCL_CLIENT_ID": "test-client"])
        defer { if process.process.isRunning { process.process.terminate() } }
        let peer = try broker.acceptClient(); defer { try? peer.close() }
        let hello = try JSONDecoder().decode(JSONValue.self, from: broker.readFrame(peer)); #expect(hello["type"] == .string("hello")); #expect(hello["clientID"] == .string("test-client")); #expect(hello["lane"] == .string("desktop")); #expect(hello["surface"] == .string("compact")); #expect(hello["token"] == .string("synthetic-test-only"))
        try peer.write(contentsOf: broker.frame(#"{"ok":true}"#) + broker.frame(notice))
        #expect(try broker.readFrame(peer) == Data(request.utf8)); #expect(try broker.readFrame(peer) == Data(request.utf8))
        var probe: UInt8 = 0; #expect(read(peer.fileDescriptor, &probe, 1) == 0)
        let frame = broker.frame(reply); try peer.write(contentsOf: frame.prefix(2)); try peer.write(contentsOf: frame.dropFirst(2) + frame); _ = shutdown(peer.fileDescriptor, SHUT_WR)
        let result = try process.finish(); #expect(result.code == 0); #expect(result.err.isEmpty); #expect(result.out == [notice, reply, reply, ""].joined(separator: "\n"))
    }

    @Test func authenticationFailsClosed() throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }; let broker = try BrokerFixture(root: harness.root); defer { close(broker.listener) }
        let token = try harness.file("pairing", "synthetic-test-only")
        let script = ["mcp", "--lane", "desktop", "--socket", broker.path], env = ["MCL_TOKEN_FILE": token.path]
        let process = try harness.start(script, input: "sensitive-stdin\n", env: env); defer { if process.process.isRunning { process.process.terminate() } }
        let peer = try broker.acceptClient(); defer { try? peer.close() }; _ = try broker.readFrame(peer)
        try peer.write(contentsOf: broker.frame(#"{"ok":false,"error":"unauthorized"}"#)); let result = try process.finish(); #expect(result.code != 0); #expect(result.out.isEmpty); #expect(!result.err.contains("synthetic-test-only")); var dummy: UInt8 = 0; #expect(read(peer.fileDescriptor, &dummy, 1) == 0)
        #expect(chmod(token.path, 0o644) == 0); let unsafe = try harness.run(script, env: env); #expect(unsafe.code != 0); #expect(unsafe.out.isEmpty); #expect(unsafe.err.contains("Unsafe client pairing file"))
    }

    @Test(arguments: [SIGINT, SIGTERM]) func signalClosesConnectedSocket(signum: Int32) throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }; let broker = try BrokerFixture(root: harness.root); defer { close(broker.listener) }
        let token = try harness.file("pairing", "signal-test")
        let process = try harness.start(["mcp", "--lane", "desktop", "--socket", broker.path], env: ["MCL_TOKEN_FILE": token.path]); defer { if process.process.isRunning { process.process.terminate() } }
        let peer = try broker.acceptClient(); defer { try? peer.close() }; _ = try broker.readFrame(peer)
        try peer.write(contentsOf: broker.frame(#"{"ok":true}"#)); var byte: UInt8 = 0; #expect(read(peer.fileDescriptor, &byte, 1) == 0)
        #expect(kill(process.process.processIdentifier, signum) == 0); let result = try process.finish(); #expect(result.out.isEmpty); #expect(process.process.terminationReason == .uncaughtSignal); #expect(result.code == signum)
    }

    @Test(arguments: ["doctor", "status"]) func checksPairedBrokerWithOnlyPing(_ command: String) throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }; let broker = try BrokerFixture(root: harness.root); defer { close(broker.listener) }
        let token = try harness.file("pairing", "doctor-test")
        let process = try harness.start([command, "--json"], env: ["MCL_STATE_DIR": harness.root.path, "MCL_TOKEN_FILE": token.path]); defer { if process.process.isRunning { process.process.terminate() } }
        let peer = try broker.acceptClient(); defer { try? peer.close() }; _ = try broker.readFrame(peer); try peer.write(contentsOf: broker.frame(#"{"ok":true}"#))
        let rpc = try JSONDecoder().decode(JSONValue.self, from: broker.readFrame(peer)); #expect(rpc["method"] == .string("ping")); try peer.write(contentsOf: broker.frame(#"{"jsonrpc":"2.0","id":"doctor","result":{}}"#))
        let result = try process.finish(); #expect(result.code == 0); #expect(try result.json()["state"] == .string("ready")); #expect(try result.json()["checks"]?.arrayValue?.first(where: { $0["name"] == .string("broker_health") })?["status"] == .string("ok"))
    }

    @Test(arguments: ["doctor", "status"]) func distinguishesUnpairedFromStopped(_ command: String) throws {
        let harness = try CLIHarness(); defer { harness.cleanup() }; let args = [command, "--json"], env = ["MCL_STATE_DIR": harness.root.path]
        let offline = try harness.run(args, env: env).json(); #expect(offline["state"] == .string("broker_not_running")); #expect(offline["next_step"]?.stringValue?.contains("Start") == true)
        let broker = try BrokerFixture(root: harness.root); defer { close(broker.listener) }
        let unpaired = try harness.run(args, env: env).json(); #expect(unpaired["state"] == .string("client_unpaired")); #expect(unpaired["next_step"]?.stringValue?.contains("Pair a Client") == true)
    }
}
