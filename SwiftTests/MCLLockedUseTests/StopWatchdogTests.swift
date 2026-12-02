import Darwin
import Dispatch
import Foundation
import MCLContracts
@testable import MCLLockedUse
import Testing

private final class TripLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [StopWatchdog.Trip] = []
    let ready = DispatchSemaphore(value: 0)

    func record(_ trip: StopWatchdog.Trip) {
        lock.withLock { events.append(trip) }
        ready.signal()
    }

    var reasons: [StopWatchdog.Trip] { lock.withLock { events } }
}

private func makePipe() throws -> (Int32, Int32) {
    var descriptors = [Int32](repeating: -1, count: 2)
    try #require(pipe(&descriptors) == 0)
    return (descriptors[0], descriptors[1])
}

@Suite struct StopWatchdogTests {
    @Test func lockRequestIsNotConfirmation() {
        #expect(LiveScreenLocker.request(using: nil) == .unavailable)
        #expect(LiveScreenLocker.request(using: {}) == .requested)
    }

    @Test(arguments: [StopWatchdog.Trip.brokerEOF, .heartbeatBacklog, .malformedHeartbeat, .heartbeatTimeout, .hardTTL])
    func deadManSwitch(reason: StopWatchdog.Trip) throws {
        let (reader, writer) = try makePipe()
        defer { if reason != .brokerEOF { _ = close(writer) } }
        switch reason {
        case .brokerEOF: _ = close(writer)
        case .heartbeatBacklog, .malformedHeartbeat, .hardTTL:
            let bytes: [UInt8] = reason == .heartbeatBacklog ? [0x48, 0x48] : [reason == .hardTTL ? 0x48 : 0x00]
            try #require(bytes.withUnsafeBytes { write(writer, $0.baseAddress, $0.count) } == bytes.count)
        default: break
        }
        let log = TripLog()
        let watchdog = try StopWatchdog(
            consumingReadFD: reader, parentPID: getppid(),
            heartbeatTimeout: reason == .heartbeatTimeout ? .milliseconds(35) : .seconds(5),
            hardTTL: reason == .hardTTL ? .milliseconds(80) : .seconds(10), tickMilliseconds: 5,
            onTrip: log.record
        )
        withExtendedLifetime(watchdog) {
            #expect(log.ready.wait(timeout: .now() + .seconds(2)) == .success)
            #expect(log.ready.wait(timeout: .now() + .milliseconds(25)) == .timedOut)
            #expect(log.reasons == [reason])
        }
    }

    @Test func refusesNonPipeWrongParentAndInvalidTiming() throws {
        let invalidFD = open("/dev/null", O_RDONLY)
        try #require(invalidFD >= 0)
        #expect(throws: StopWatchdog.StartupError.invalidPipe) {
            _ = try StopWatchdog(consumingReadFD: invalidFD) { _ in }
        }
        for invalidTime in [false, true] {
            let (reader, writer) = try makePipe()
            defer { _ = close(writer) }
            #expect(throws: invalidTime ? StopWatchdog.StartupError.invalidTiming : .invalidParent) {
                _ = try StopWatchdog(consumingReadFD: reader, parentPID: getpid(), hardTTL: invalidTime ? .seconds(61) : .seconds(60)) { _ in }
            }
        }
    }

    @Test func statusCompatibility() throws {
        let permissions = PermissionSnapshot(accessibility: .unknown, screenRecording: .unknown, eventSynthesis: .unknown)
        let legacy = SystemStatusReport(sessionState: .locked, permissions: permissions)
        let data = try JSONEncoder().encode(legacy)
        let dictionary = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(dictionary["lockedUse"] == nil)
        #expect(try JSONDecoder().decode(SystemStatusReport.self, from: data) == legacy)
        let status = LockedUseStatus(installed: true, pausedUntilManualUnlock: true, lastRelockReason: "pipe EOF")
        #expect(!status.enabled && !status.guardianReady && !status.pluginRegistered && status.activeLeaseID == nil)
        let current = SystemStatusReport(sessionState: .locked, permissions: permissions, lockedUse: status)
        #expect(try JSONDecoder().decode(SystemStatusReport.self, from: JSONEncoder().encode(current)) == current)
    }
}
