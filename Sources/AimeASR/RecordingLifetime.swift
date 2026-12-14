import Foundation

/// Cancellation is terminal. A late async startup cannot acquire capture afterwards.
final class RecordingLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func check() throws { if isCancelled || Task.isCancelled { throw CancellationError() } }
    func withActive<T>(_ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled, !Task.isCancelled else { throw CancellationError() }
        return try body()
    }
    func cancel(stopCapture: () -> Void) {
        lock.lock()
        cancelled = true
        lock.unlock()
        // The lock above joins an in-progress synchronous acquire. Future acquires fail.
        stopCapture()
    }
}
