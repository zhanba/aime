import Foundation

/// One microphone owner per daemon, including startup, finalization and cleanup.
/// Actor reentrancy is guarded by the lease identity across every suspension point.
public actor RecordingCoordinator {
    public static let shared = RecordingCoordinator()
    private final class Lease {
        let key: String
        let owner: String
        let session: ASRSession
        let cancelled = RequestCancellation()
        let start: Task<Void, Error>
        var finishing = false
        var finish: Task<ASRResult, Error>?
        var cleanup: Task<Void, Never>?
        init(owner: String, id: String, session: ASRSession, config: ASRSessionConfig) {
            self.owner = owner
            key = owner + "/" + id
            self.session = session
            start = Task { try await withTimeout(seconds: 20) { try await session.start(config: config) }; try Task.checkCancellation() }
        }
    }
    private var active: Lease?
    private var cancelledKeys: [String] = []
    public init() {}

    public func start(owner: String, id: String, config: ASRSessionConfig,
                      isValid: () -> Bool = { true }, makeSession: () -> ASRSession) async -> String? {
        guard isValid(), !cancelledKeys.contains(owner + "/" + id) else { return "会话已取消" }
        guard active == nil else { return "另一段录音正在启动、录制或结束" }
        let lease = Lease(owner: owner, id: id, session: makeSession(), config: config)
        active = lease
        do {
            try await lease.start.value
            guard active === lease, !lease.cancelled.isCancelled else { throw CancellationError() }
            return nil
        } catch {
            await clean(lease)
            return error.localizedDescription
        }
    }

    public func updateContext(owner: String, id: String, contextHint: String?, hotwords: [String]?) {
        guard let lease = active, lease.key == owner + "/" + id, !lease.cancelled.isCancelled else { return }
        lease.session.updateContext(contextHint: contextHint, hotwords: hotwords)
    }

    public func finish(owner: String, id: String) async throws -> ASRResult {
        guard let lease = active, lease.key == owner + "/" + id, !lease.finishing else {
            throw AimeError.daemonUnavailable("没有匹配的进行中会话")
        }
        lease.finishing = true
        do {
            try await lease.start.value
            guard active === lease, !lease.cancelled.isCancelled else { throw CancellationError() }
            let task = Task { try await withTimeout(seconds: 60) { try await lease.session.finish() } }
            lease.finish = task
            let result = try await task.value
            guard active === lease, !lease.cancelled.isCancelled else { throw CancellationError() }
            active = nil
            return result
        } catch {
            await clean(lease)
            throw error
        }
    }

    public func cancel(owner: String, id: String? = nil) async {
        if let id {
            cancelledKeys.append(owner + "/" + id)
            if cancelledKeys.count > 256 { cancelledKeys.removeFirst(cancelledKeys.count - 256) }
        }
        guard let lease = active, lease.owner == owner,
              id == nil || lease.key == owner + "/" + id! else { return }
        await clean(lease)
    }

    private func clean(_ lease: Lease) async {
        lease.cancelled.cancel()
        lease.start.cancel()
        lease.finish?.cancel()
        if lease.cleanup == nil {
            lease.cleanup = Task {
                // cancel() must stop capture and make any suspended start terminal.
                await lease.session.cancel()
                _ = await lease.start.result
                if let finish = lease.finish { _ = await finish.result }
            }
        }
        await lease.cleanup?.value
        if active === lease { active = nil }
    }
}
