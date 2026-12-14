import Foundation

// MARK: - 代理后端（把 ASRBackend/ASRSession 的调用转发给 daemon）

public final class XPCProxyBackend: ASRBackend {
    public let id: ASRBackendID = .qwen3ASR // 透传后端，实际引擎由 config.backend 决定
    public var onProgress: ((String?) -> Void)?

    private let client: DaemonClient

    public init(client: DaemonClient) {
        self.client = client
    }

    public func prepareModel(config: ASRSessionConfig) async throws {
        client.onProgress = { [weak self] status in
            self?.onProgress?(status.isEmpty ? nil : status)
        }
        let json = try JSONEncoder().encode(config)
        if let error = await client.prepare(configJSON: json) {
            throw AimeError.daemonUnavailable(error)
        }
    }

    public func makeSession() -> ASRSession {
        XPCProxySession(client: client)
    }
}

public final class XPCProxySession: ASRSession {
    public var onUpdate: (@MainActor (String) -> Void)?
    public var onLevel: (@MainActor (Float) -> Void)?
    public var onCaptureReady: (@MainActor (Bool) -> Void)?

    private let client: VoiceTransport
    private let sessionID = UUID().uuidString
    private let lock = NSLock()
    private var started = false
    private var cancelled = false

    public init(client: VoiceTransport) { self.client = client }

    private func begin() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !started, !cancelled else { return false }
        started = true
        return true
    }

    public func start(config: ASRSessionConfig) async throws {
        let json = try JSONEncoder().encode(config)
        guard begin(), !Task.isCancelled else { throw CancellationError() }
        let callbacks = VoiceCallbacks(
            onUpdate: { [weak self] text in Task { @MainActor in self?.onUpdate?(text) } },
            onLevel: { [weak self] level in Task { @MainActor in self?.onLevel?(level) } },
            onCaptureReady: { [weak self] bluetooth in Task { @MainActor in self?.onCaptureReady?(bluetooth) } }
        )
        if let error = await client.startSession(configJSON: json, sessionID: sessionID, callbacks: callbacks) {
            throw AimeError.daemonUnavailable(error)
        }
    }

    public func updateContext(contextHint: String?, hotwords: [String]?) {
        guard let json = try? JSONEncoder().encode(ASRSessionContext(contextHint: contextHint, hotwords: hotwords)) else {
            return
        }
        client.updateSessionContext(sessionID: sessionID, contextJSON: json)
    }

    public func finish() async throws -> ASRResult {
        switch await client.finishSession(sessionID: sessionID) {
        case .success(let result): return result
        case .failure(let error): throw error
        }
    }

    private func markCancelled() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let needsCancel = started && !cancelled
        cancelled = true
        return needsCancel
    }

    public func cancel() async {
        if markCancelled() { client.cancelSession(sessionID: sessionID) }
    }
}
