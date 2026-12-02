import Foundation
import Testing
import MCLContracts
@testable import MCLBrowserCDP

@Suite struct WorkerTests {
    @Test func chrome158StderrParserHandlesChunksNoiseAndOverlongLines() {
        let path = "/devtools/browser/3c5c70ee-b7e6-41d7-a507-6f7781ff89c7"
        let address = "ws://127.0.0.1:58723" + path, announcement = "DevTools listening on " + address
        for suffix in ["\n", "\r\n"] {
            var parser = HeadlessStderrParser(), result: URL?
            let lines = [String(repeating: "a", count: 5000) + announcement, "prefix " + announcement,
                         announcement.replacingOccurrences(of: "127.0.0.1", with: "example.test"), announcement + "?extra",
                         announcement + "\u{0000}ignored", "DevTools listening on ws://127.0.0.1:0" + path]
            let noise = Array((lines.joined(separator: "\n") + "\n").utf8)
            #expect(parser.consume(noise[...]) == nil)
            for byte in (announcement + suffix).utf8 { result = parser.consume([byte][...]) ?? result }
            #expect(result?.absoluteString == address)
        }
    }

    @Test func startupDeadlineTerminatesWorkerAndReleasesLock() async throws {
        let temp = try Scratch(), config = try HeadlessWorkerConfiguration(id: "qa")
        let stalled = FakeWorker { try await Task.sleep(for: .seconds(60)); throw CancellationError() }
        let supervisor = try HeadlessWorkerSupervisor(workersRoot: temp.root, personalRoots: [], workers: [config], startupTimeout: .milliseconds(50)) { _ in stalled }
        await expectCode(.timeout) { _ = try await supervisor.start(workerID: "qa") }
        #expect(!stalled.isRunning)
        let successor = try HeadlessWorkerSupervisor(workersRoot: temp.root, personalRoots: [], workers: [config]) { _ in FakeWorker() }
        let lease = try await successor.start(workerID: "qa"); await successor.stop(lease)
    }

    @Test func cancellationDuringWorkerStartupTerminatesBeforeReturning() async throws {
        let temp = try Scratch(), config = try HeadlessWorkerConfiguration(id: "qa"), entered = Counter()
        let stalled = FakeWorker { await entered.increment(); try await Task.sleep(for: .seconds(60)); throw CancellationError() }
        let supervisor = try HeadlessWorkerSupervisor(workersRoot: temp.root, personalRoots: [], workers: [config]) { _ in stalled }
        let starting = Task { try await supervisor.start(workerID: "qa") }; await entered.wait(for: 1)
        await expectCode(.busy) { _ = try await supervisor.start(workerID: "qa") }
        starting.cancel(); await #expect(throws: CancellationError.self) { try await starting.value }
        #expect(!stalled.isRunning)
    }

    @Test func termIgnoringMockChildIsKilledAndReapedExactlyOnce() async throws {
        let script = "trap '' TERM; printf 'DevTools listening on ws://127.0.0.1:51342/devtools/browser/80000000-0000-4000-8000-000000000001\\n' >&2; exec /bin/sleep 5"
        let process = try ChromeProcess(executable: "/bin/sh", arguments: ["-c", script], grace: .milliseconds(50))
        defer { process.terminate() }
        #expect(try await process.listeningEndpoint().port == 51342)
        let start = ContinuousClock.now
        process.terminate(); process.terminate(); await process.waitForExit(); process.terminate()
        #expect(start.duration(to: .now) < .seconds(4))
        var status: Int32 = 0
        let result = waitpid(process.processID, &status, WNOHANG), waitError = errno
        #expect(!process.isRunning && result == -1 && waitError == ECHILD)
    }

    @Test func mismatchBetweenWorkerStderrAndFileRefusesBeforeConnect() async throws {
        let temp = try Scratch(), supervisor = try HeadlessWorkerSupervisor(workersRoot: temp.root, personalRoots: [], workers: [try .init(id: "qa")]) { _ in FakeWorker() }
        let lease = try await supervisor.start(workerID: "qa"), handshakes = Counter()
        try Data(#"{"profile":{"info_cache":{"Default":{}}}}"#.utf8).write(to: lease.profileRoot.appendingPathComponent("Local State"))
        try Data("34567\n/devtools/browser/different".utf8).write(to: lease.profileRoot.appendingPathComponent("DevToolsActivePort"))
        let discovery = try ChromeDiscovery(userDataRoot: lease.profileRoot)
        let coordinator = ChromeConsentCoordinator(connect: { _ in await handshakes.increment(); return FakeCDP() })
        await expectCode(.securityUnverified) { _ = try await TabLedger.start(discovery: discovery, worker: lease, coordinator: coordinator) { _ in } }
        #expect(await handshakes.total == 0); await supervisor.stop(lease)
    }

    @Test func rejectsOverlappingAndSymlinkedPathsBeforeLaunch() async throws {
        let temp = try Scratch(), config = try HeadlessWorkerConfiguration(id: "test"), calls = LockedList<[String]>()
        let launch: HeadlessWorkerSupervisor.Launcher = { calls.append($0); return FakeWorker() }
        for personal in [temp.root, temp.root.deletingLastPathComponent(), temp.root.appendingPathComponent("nested"), URL(fileURLWithPath: temp.root.path.uppercased())] {
            let supervisor = try HeadlessWorkerSupervisor(workersRoot: temp.root, personalRoots: [personal], workers: [config], launch: launch)
            await expectCode(.securityUnverified) { _ = try await supervisor.start(workerID: "test") }
        }
        let alias = temp.root.appendingPathComponent("test")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: temp.root)
        let supervisor = try HeadlessWorkerSupervisor(workersRoot: temp.root, personalRoots: [], workers: [config], launch: launch)
        await expectCode(.securityUnverified) { _ = try await supervisor.start(workerID: "test") }
        #expect(calls.values.isEmpty)
    }

    @Test func workerIsPrivateAndLockSurvivesConcurrentSupervisors() async throws {
        let temp = try Scratch(), config = try HeadlessWorkerConfiguration(id: "render"), arguments = LockedList<[String]>()
        let launch: HeadlessWorkerSupervisor.Launcher = { arguments.append($0); return FakeWorker() }
        let first = try HeadlessWorkerSupervisor(workersRoot: temp.root, personalRoots: [], workers: [config], launch: launch)
        let second = try HeadlessWorkerSupervisor(workersRoot: temp.root, personalRoots: [], workers: [config], launch: launch)
        let lease = try await first.start(workerID: "render")
        await expectCode(.busy) { _ = try await first.start(workerID: "render") }
        await expectCode(.busy) { _ = try await second.start(workerID: "render") }
        let flags = try #require(arguments.values.first)
        #expect(flags.contains("--headless=new") && flags.contains("--window-size=1440,900"))
        #expect(Set(["--remote-debugging-port=0", "--no-first-run", "--no-default-browser-check", "--disable-background-networking"]).isSubset(of: flags))
        #expect(flags.contains("--user-data-dir=\(temp.root.path)/render/profile"))
        #expect(!flags.contains("--no-sandbox") && flags.contains("--remote-debugging-address=127.0.0.1"))
        await first.stop(lease)
        let next = try await second.start(workerID: "render")
        await first.stop(lease); #expect(next.isRunning)
        await second.stop(next); #expect(!next.isRunning)
        #expect(arguments.values.count == 2)
    }

    @Test func refusesExistingSingletonAndRedirectedDefaultProfile() async throws {
        let temp = try Scratch(), config = try HeadlessWorkerConfiguration(id: "test"), launches = LockedList<[String]>()
        let supervisor = try HeadlessWorkerSupervisor(workersRoot: temp.root, personalRoots: [], workers: [config]) { launches.append($0); return FakeWorker() }
        let lease = try await supervisor.start(workerID: "test"); await supervisor.stop(lease)
        let singleton = lease.profileRoot.appendingPathComponent("SingletonLock")
        try FileManager.default.createSymbolicLink(atPath: singleton.path, withDestinationPath: "fixture-9876")
        await expectCode(.busy) { _ = try await supervisor.start(workerID: "test") }
        try FileManager.default.removeItem(at: singleton)
        try FileManager.default.createSymbolicLink(at: lease.profileRoot.appendingPathComponent("Default"), withDestinationURL: temp.root)
        await expectCode(.securityUnverified) { _ = try await supervisor.start(workerID: "test") }
        #expect(launches.values.count == 1)
    }
}
