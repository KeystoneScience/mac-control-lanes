import Foundation
import MCLContracts

actor EvaluationDeadline {
    private var waiter: CheckedContinuation<JSONValue, any Error>?
    private var work: Task<Void, Never>?, timer: Task<Void, Never>?

    func run(timeoutMS: Int, operation: @escaping @Sendable () async throws -> JSONValue) async throws -> JSONValue {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: failure(.cancelled)); return }
                waiter = continuation
                timer = Task {
                    do { try await Task.sleep(for: .milliseconds(timeoutMS)) } catch { return }
                    finish(.failure(failure(.timeout)))
                }
                work = Task {
                    do { try Task.checkCancellation(); let value = try await operation(); finish(.success(value)) }
                    catch { finish(.failure(error)) }
                }
            }
        } onCancel: { Task { await self.finish(.failure(failure(.cancelled))) } }
    }

    private func finish(_ result: Result<JSONValue, any Error>) {
        guard let waiter else { return }
        self.waiter = nil; timer?.cancel(); work?.cancel(); timer = nil; work = nil
        waiter.resume(with: result)
    }
}
