import Foundation
import Testing
import MCLContracts
@testable import MCLBrowserCDP

@Suite struct WorkerTests {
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
