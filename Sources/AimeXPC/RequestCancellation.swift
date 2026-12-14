import Foundation

/// Shared by transport and synchronous decoders; safe to check between beam steps.
public final class RequestCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let deadline: Date?
    public init(deadline: Date? = nil) { self.deadline = deadline }
    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled || (deadline.map { Date() >= $0 } ?? false)
    }
}

/// Latest-wins applies to one client only, including work already executing.
public final class RequestScheduler {
    private let lock = NSLock()
    private var current: [String: (id: String, token: RequestCancellation)] = [:]
    public init() {}
    public func begin(owner: String, id: String, deadline: Date?) -> RequestCancellation {
        lock.lock(); defer { lock.unlock() }
        current[owner]?.token.cancel()
        let token = RequestCancellation(deadline: deadline)
        current[owner] = (id, token)
        return token
    }
    public func cancel(owner: String, id: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard let item = current[owner], id == nil || item.id == id else { return }
        item.token.cancel()
        current.removeValue(forKey: owner)
    }
    public func finish(owner: String, id: String) {
        lock.lock(); defer { lock.unlock() }
        if current[owner]?.id == id { current.removeValue(forKey: owner) }
    }
}
