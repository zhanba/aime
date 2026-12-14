import Foundation

/// A deadline bounds the caller, including work that does not cooperate with Task.cancel().
/// The owner must explicitly stop its external resource when cancellation/timeout is reported.
public func withTimeout<T>(seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    let race = DeadlineRace<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { reply in
            race.install(reply)
            let worker = Task {
                do { try Task.checkCancellation(); race.complete(.success(try await work())) }
                catch { race.complete(.failure(error)) }
            }
            let timer = Task {
                do { try await Task.sleep(for: .seconds(max(0, seconds))) }
                catch { return }
                race.cancel()
            }
            race.attach(worker: worker, timer: timer)
        }
    } onCancel: { race.cancel() }
}

private final class DeadlineRace<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    private var reply: CheckedContinuation<T, Error>?
    private var tasks: [Task<Void, Never>] = []
    func install(_ value: CheckedContinuation<T, Error>) {
        lock.lock()
        if let result { lock.unlock(); value.resume(with: result); return }
        reply = value
        lock.unlock()
    }
    func attach(worker: Task<Void, Never>, timer: Task<Void, Never>) {
        lock.lock()
        if result != nil { lock.unlock(); worker.cancel(); timer.cancel(); return }
        tasks = [worker, timer]
        lock.unlock()
    }
    func cancel() { complete(.failure(CancellationError())) }
    func complete(_ value: Result<T, Error>) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = value
        let continuation = reply
        reply = nil
        let pending = tasks
        tasks = []
        lock.unlock()
        pending.forEach { $0.cancel() }
        continuation?.resume(with: value)
    }
}
