import Darwin
import Dispatch

public final class StopWatchdog: @unchecked Sendable {
    public enum Trip: String, Equatable, Sendable {
        case brokerEOF, brokerExited, heartbeatTimeout, hardTTL, malformedHeartbeat, heartbeatBacklog, readFault
    }

    public enum StartupError: Error, Equatable {
        case invalidTiming, invalidPipe, invalidParent
    }

    public static let heartbeatByte: UInt8 = 0x48
    private let queue = DispatchQueue(label: "com.mac-control-lanes.guardian.watchdog")
    private let reader: DispatchSourceRead
    private let process: DispatchSourceProcess?
    private let timer: DispatchSourceTimer
    private let readFD: Int32
    private let parentPID: pid_t?
    private let onTrip: @Sendable (Trip) -> Void
    private let heartbeatTimeout: Duration
    private let deadline: ContinuousClock.Instant
    private var lastHeartbeat: ContinuousClock.Instant
    private var tripped = false

    public init(
        consumingReadFD readFD: Int32, parentPID: pid_t? = nil,
        heartbeatTimeout: Duration = .seconds(3), hardTTL: Duration = .seconds(60),
        tickMilliseconds: Int = 100, onTrip: @escaping @Sendable (Trip) -> Void
    ) throws {
        var transferred = false
        defer { if !transferred { _ = close(readFD) } }
        guard heartbeatTimeout > .zero, hardTTL > .zero, hardTTL <= .seconds(60),
            heartbeatTimeout <= .seconds(60), (1...1000).contains(tickMilliseconds)
        else { throw StartupError.invalidTiming }
        if let parentPID, parentPID <= 1 || parentPID != getppid() { throw StartupError.invalidParent }
        var info = stat()
        let flags = fcntl(readFD, F_GETFL)
        guard fstat(readFD, &info) == 0, info.st_mode & S_IFMT == S_IFIFO,
            flags >= 0, flags & O_ACCMODE == O_RDONLY,
            fcntl(readFD, F_SETFD, FD_CLOEXEC) == 0, fcntl(readFD, F_SETFL, flags | O_NONBLOCK) == 0
        else { throw StartupError.invalidPipe }

        self.readFD = readFD
        self.parentPID = parentPID
        self.onTrip = onTrip
        self.heartbeatTimeout = heartbeatTimeout
        let now = ContinuousClock.now
        self.lastHeartbeat = now
        self.deadline = now.advanced(by: hardTTL)
        reader = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: queue)
        if let parentPID {
            process = DispatchSource.makeProcessSource(identifier: parentPID, eventMask: .exit, queue: queue)
        } else {
            process = nil
        }
        timer = DispatchSource.makeTimerSource(queue: queue)
        reader.setCancelHandler { _ = close(readFD) }
        reader.setEventHandler { [weak self] in self?.readHeartbeat() }
        process?.setEventHandler { [weak self] in self?.trip(.brokerExited) }
        timer.setEventHandler { [weak self] in _ = self?.checkDeadlines(at: .now) }
        timer.schedule(deadline: .now(), repeating: .milliseconds(tickMilliseconds), leeway: .milliseconds(1))
        transferred = true
        reader.activate()
        process?.activate()
        timer.activate()
    }

    deinit {
        reader.cancel()
        process?.cancel()
        timer.cancel()
    }

    private func checkDeadlines(at now: ContinuousClock.Instant) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !tripped else { return false }
        if now >= deadline { trip(.hardTTL); return false }
        if let parentPID, parentPID != getppid() { trip(.brokerExited); return false }
        if now >= lastHeartbeat.advanced(by: heartbeatTimeout) { trip(.heartbeatTimeout); return false }
        return true
    }

    private func readHeartbeat() {
        guard checkDeadlines(at: .now) else { return }
        var bytes: (UInt8, UInt8) = (0, 0)
        let count = withUnsafeMutableBytes(of: &bytes) { Darwin.read(readFD, $0.baseAddress, $0.count) }
        switch count {
        case 0: trip(.brokerEOF)
        case 1:
            guard bytes.0 == Self.heartbeatByte else { trip(.malformedHeartbeat); return }
            let now = ContinuousClock.now
            if checkDeadlines(at: now) { lastHeartbeat = now }
        case 2: trip(.heartbeatBacklog)
        default:
            if errno != EINTR && errno != EAGAIN { trip(.readFault) }
        }
    }

    private func trip(_ reason: Trip) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !tripped else { return }
        tripped = true
        reader.cancel()
        process?.cancel()
        timer.cancel()
        onTrip(reason)
    }
}
