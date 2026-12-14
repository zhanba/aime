import Foundation

/// One hotkey gesture, including asynchronous backend selection. Owned by AppState.
/// Releasing before acquisition cancels selection; after acquisition it waits for startup.
@MainActor
public final class ASRSessionOperation {
    private var active = true
    private var ending = false
    private var session: ASRSession?
    private var pendingContext: (hint: String?, hotwords: [String]?)?
    private var startTask: Task<Void, Error>?
    private var finishTask: Task<ASRResult?, Error>?
    public var onUpdate: ((String) -> Void)?
    public var onLevel: ((Float) -> Void)?
    public var onCaptureReady: ((Bool) -> Void)?

    public init() {}
    public var isRecording: Bool { active && !ending && startTask != nil }

    public func updateContext(contextHint: String?, hotwords: [String]?) {
        guard active, !ending else { return }
        if let session {
            session.updateContext(contextHint: contextHint, hotwords: hotwords)
        } else {
            pendingContext = (contextHint, hotwords)
        }
    }

    @discardableResult
    public func start(config: ASRSessionConfig, makeSession: @escaping @MainActor () async -> ASRSession) -> Task<Void, Error> {
        precondition(startTask == nil, "Each gesture must use a new operation")
        let task = Task { @MainActor in
            guard self.active, !Task.isCancelled else { throw CancellationError() }
            let session = await makeSession()
            // An unstarted session owns no recording and must not cancel another one.
            guard self.active, !Task.isCancelled else { throw CancellationError() }
            self.session = session
            var startConfig = config
            if let pending = self.pendingContext {
                self.pendingContext = nil
                startConfig.contextHint = pending.hint ?? startConfig.contextHint
                startConfig.hotwords = pending.hotwords ?? startConfig.hotwords
            }
            session.onUpdate = { [weak self] text in
                guard let self, self.active, !self.ending else { return }
                self.onUpdate?(text)
            }
            session.onLevel = { [weak self] level in
                guard let self, self.active, !self.ending else { return }
                self.onLevel?(level)
            }
            session.onCaptureReady = { [weak self] bluetooth in
                guard let self, self.active, !self.ending else { return }
                self.onCaptureReady?(bluetooth)
            }
            do { try await withTimeout(seconds: 20) { try await session.start(config: startConfig) } }
            catch {
                if self.active {
                    self.active = false
                    self.session = nil
                    await session.cancel()
                }
                throw error
            }
            guard self.active, !Task.isCancelled else { throw CancellationError() }
        }
        startTask = task
        return task
    }

    /// Synchronous transition prevents a queued backend resolution from racing key-up.
    public func finish() -> Task<ASRResult?, Error> {
        if let finishTask { return finishTask }
        ending = true
        guard active, let session else {
            cancel()
            return Task { nil }
        }
        let start = startTask
        let task = Task { @MainActor in
            try await start?.value
            guard self.active, !Task.isCancelled else { throw CancellationError() }
            do {
                let result = try await withTimeout(seconds: 60) { try await session.finish() }
                guard self.active, !Task.isCancelled else { throw CancellationError() }
                self.active = false
                self.session = nil
                return Optional(result)
            } catch {
                if self.active {
                    self.active = false
                    self.session = nil
                    await session.cancel()
                }
                throw error
            }
        }
        finishTask = task
        return task
    }

    public func cancel() {
        guard active else { return }
        active = false
        startTask?.cancel()
        finishTask?.cancel()
        let start = startTask
        let finish = finishTask
        if let session {
            self.session = nil
            // Stop capture and unblock the backend before joining its task wrappers.
            Task {
                await session.cancel()
                _ = await start?.result
                _ = await finish?.result
            }
        }
    }
}
