import Foundation

/// daemon 的 XPC 客户端与代理后端（app 与 aime-ime 共用）。

// MARK: - XPC 客户端

/// NSXPCConnection 封装。语音 ID 与回调作为同一快照发布和读取。
public final class DaemonClient: NSObject, AimeDaemonClientXPC, @unchecked Sendable {
    private var connection: NSXPCConnection?
    private let lock = NSLock()
    private let requests = DispatchQueue(label: "aime.xpc.requests")

    private var voice: (id: String, callbacks: VoiceCallbacks)?
    private var remoteOverride: AimeDaemonXPC?

    private var handlerProgress: ((String) -> Void)?
    public var onProgress: ((String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return handlerProgress }
        set { lock.lock(); handlerProgress = newValue; lock.unlock() }
    }
    override public init() {
        super.init()
    }

    /// In-process protocol implementation for transport regression tests.
    init(remote: AimeDaemonXPC) {
        remoteOverride = remote
        super.init()
    }

    deinit { connection?.invalidate() }

    private func remoteProxy() -> AimeDaemonXPC? {
        remoteOverride ?? (activeConnection().remoteObjectProxyWithErrorHandler { _ in } as? AimeDaemonXPC)
    }

    private func activeConnection() -> NSXPCConnection {
        lock.lock()
        defer { lock.unlock() }
        if let connection { return connection }
        let conn = NSXPCConnection(machServiceName: aimeDaemonMachServiceName)
        conn.remoteObjectInterface = NSXPCInterface(with: AimeDaemonXPC.self)
        conn.exportedInterface = NSXPCInterface(with: AimeDaemonClientXPC.self)
        conn.exportedObject = WeakDaemonCallbacks(self)
        conn.invalidationHandler = { [weak self, weak conn] in if let conn { self?.dropConnection(conn) } }
        conn.interruptionHandler = { [weak self, weak conn] in
            if let conn { self?.dropConnection(conn); conn.invalidate() }
        }
        conn.resume()
        connection = conn
        return conn
    }

    private func dropConnection(_ old: NSXPCConnection) {
        lock.lock()
        if connection === old { connection = nil }
        lock.unlock()
    }

    /// 取远端代理；错误（daemon 未运行等）统一走 continuation 的 nil/错误分支。
    /// resumeOnce 防止 reply 与 errorHandler 双回调导致 continuation 二次恢复。
    private func withProxy<T>(
        timeout: TimeInterval = 15,
        onCancel: @escaping @Sendable () -> Void = {},
        _ body: @escaping (AimeDaemonXPC, @escaping (T) -> Void) -> Void
    ) async -> T? {
        let gate = ReplyGate<T>(onCancel: { [weak self] in self?.requests.async(execute: onCancel) })
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.install(continuation)
                if Task.isCancelled { gate.cancel(); return }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak gate] in gate?.cancel() }
                requests.async {
                    guard gate.isPending else { return }
                    let daemon = self.remoteOverride ?? (self.activeConnection().remoteObjectProxyWithErrorHandler { _ in gate.finish(nil) } as? AimeDaemonXPC)
                    guard let daemon else { gate.finish(nil); return }
                    body(daemon) { gate.finish($0) }
                }
            }
        } onCancel: { gate.cancel() }
    }

    private func cancelPinyin(_ id: String) {
        remoteProxy()?
            .cancelPinyin(requestID: id)
    }

    public func ping() async -> String? {
        let result: String? = await withProxy(timeout: 5) { daemon, done in daemon.ping(reply: done) }
        guard let result, result.contains("protocol=\(aimeDaemonProtocolVersion) ") else { return nil }
        return result
    }

    /// 返回错误描述；nil 表示成功；连接失败返回占位错误。
    public func prepare(configJSON: Data) async -> String? {
        let result: String?? = await withProxy(timeout: 600) { daemon, done in
            daemon.prepare(configJSON: configJSON, reply: done)
        }
        guard let inner = result else { return "无法连接后台服务" }
        return inner
    }

    private func setVoice(_ id: String, callbacks: VoiceCallbacks) {
        lock.lock()
        let old = voice?.id
        voice = (id, callbacks)
        lock.unlock()
        if let old, old != id { requests.async { self.cancelVoice(old) } }
    }
    private func callbacks(for id: String) -> VoiceCallbacks? {
        lock.lock(); defer { lock.unlock() }
        return voice?.id == id ? voice?.callbacks : nil
    }
    private func clearVoiceID(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        if voice?.id == id { voice = nil }
    }
    private func cancelVoice(_ id: String) {
        remoteProxy()?
            .cancelSession(sessionID: id)
    }

    public func startSession(configJSON: Data, sessionID id: String, callbacks: VoiceCallbacks = .init()) async -> String? {
        guard !Task.isCancelled else { return "会话已取消" }
        setVoice(id, callbacks: callbacks)
        let result: String?? = await withProxy(timeout: 20, onCancel: { self.cancelVoice(id) }) { daemon, done in
            daemon.startSession(configJSON: configJSON, sessionID: id, reply: done)
        }
        guard let inner = result else { clearVoiceID(id); return "无法连接后台服务" }
        if inner != nil { clearVoiceID(id) }
        return inner
    }

    public func updateSessionContext(sessionID id: String, contextJSON: Data) {
        guard callbacks(for: id) != nil else { return }
        requests.async { [weak self] in
            guard let self, self.callbacks(for: id) != nil else { return }
            self.remoteProxy()?.updateSessionContext(sessionID: id, contextJSON: contextJSON)
        }
    }

    public func finishSession(sessionID id: String) async -> Result<ASRResult, AimeError> {
        guard callbacks(for: id) != nil else { return .failure(.daemonUnavailable("没有进行中的会话")) }
        defer { clearVoiceID(id) }
        struct Reply { let data: Data?; let error: String? }
        let reply: Reply? = await withProxy(timeout: 60, onCancel: { self.cancelVoice(id) }) { daemon, done in
            daemon.finishSession(sessionID: id) { data, error in done(Reply(data: data, error: error)) }
        }
        guard let reply else { return .failure(.daemonUnavailable("连接中断")) }
        if let error = reply.error { return .failure(.daemonUnavailable(error)) }
        guard let data = reply.data, let result = try? JSONDecoder().decode(ASRResult.self, from: data) else {
            return .failure(.daemonUnavailable("返回数据无法解析"))
        }
        return .success(result)
    }

    public func cancelSession(sessionID id: String) {
        clearVoiceID(id)
        requests.async { self.cancelVoice(id) }
    }

    /// 本地拼音 LLM 转换。nil = 不可用/被更新请求挤掉/出错——调用方降级即可。
    /// 首次调用触发 daemon 侧模型加载（秒级），之后单句 ~150ms。
    public func convertPinyin(raw: String, fuzzyRuleIDs: [String], context: String? = nil) async -> String? {
        let id = UUID().uuidString
        let request = PinyinConvertRequest(raw: raw, fuzzyRuleIDs: fuzzyRuleIDs, context: context,
                                           requestID: id, deadline: Date().addingTimeInterval(5))
        guard let data = try? JSONEncoder().encode(request) else { return nil }
        struct Reply { let sentence: String?; let error: String? }
        let reply: Reply? = await withProxy(timeout: 5, onCancel: { self.cancelPinyin(id) }) { daemon, done in
            daemon.convertPinyin(requestJSON: data) { sentence, error in
                done(Reply(sentence: sentence, error: error))
            }
        }
        if let error = reply?.error {
            NSLog("aime convertPinyin 失败: \(error)")
        }
        return reply?.sentence
    }

    public struct PinyinQueryResult: Sendable {
        public var sentences: [String]
        public var topMargin: Double?
        public var elapsedMs: Int
        public var status: String

        public init(sentences: [String], topMargin: Double?, elapsedMs: Int, status: String) {
            self.sentences = sentences
            self.topMargin = topMargin
            self.elapsedMs = elapsedMs
            self.status = status
        }
    }

    /// 本地拼音 LLM 的前 limit 条候选（降序，首条即 convertPinyin 的结果）。
    /// 空数组 = 不可用/被挤掉/无合法路径，调用方降级即可。
    /// 取消/超时直接返回，不重发旧请求；ping 要求匹配协议版本。
    public func convertPinyinTopK(
        raw: String, fuzzyRuleIDs: [String], context: String? = nil, limit: Int
    ) async -> [String] {
        await convertPinyinTopKDetailed(
            raw: raw, fuzzyRuleIDs: fuzzyRuleIDs, context: context, limit: limit
        ).sentences
    }

    /// 同 convertPinyinTopK，附加置信度分差、耗时与状态码供诊断日志与门控使用。
    public func convertPinyinTopKDetailed(
        raw: String, fuzzyRuleIDs: [String], context: String? = nil, limit: Int
    ) async -> PinyinQueryResult {
        let began = Date()
        let id = UUID().uuidString
        let request = PinyinConvertRequest(
            raw: raw, fuzzyRuleIDs: fuzzyRuleIDs, context: context, limit: limit,
            requestID: id, deadline: Date().addingTimeInterval(5))
        guard let data = try? JSONEncoder().encode(request) else {
            return PinyinQueryResult(sentences: [], topMargin: nil, elapsedMs: 0, status: "encode_err")
        }
        struct Reply { let data: Data?; let error: String? }
        let reply: Reply? = await withProxy(timeout: 5, onCancel: { self.cancelPinyin(id) }) { daemon, done in
            daemon.convertPinyinTopK(requestJSON: data) { payload, error in
                done(Reply(data: payload, error: error))
            }
        }
        let elapsedMs = Int(Date().timeIntervalSince(began) * 1000)
        // Timeout/cancellation must not launch a second, obsolete conversion.
        if Task.isCancelled {
            return PinyinQueryResult(sentences: [], topMargin: nil, elapsedMs: elapsedMs, status: "cancelled")
        }
        guard let reply else {
            return PinyinQueryResult(sentences: [], topMargin: nil, elapsedMs: elapsedMs, status: "timeout_or_ipc")
        }
        if let error = reply.error {
            NSLog("aime convertPinyinTopK 失败: \(error)")
            return PinyinQueryResult(sentences: [], topMargin: nil, elapsedMs: elapsedMs, status: "error:\(error)")
        }
        guard let payload = reply.data,
              let response = try? JSONDecoder().decode(PinyinConvertResponse.self, from: payload)
        else {
            return PinyinQueryResult(sentences: [], topMargin: nil, elapsedMs: elapsedMs, status: "superseded")
        }
        return PinyinQueryResult(
            sentences: response.sentences,
            topMargin: response.topMargin,
            elapsedMs: elapsedMs,
            status: response.sentences.isEmpty ? "empty" : "ok"
        )
    }

    // MARK: AimeDaemonClientXPC（daemon → 客户端回调）

    public func transcriptUpdate(_ text: String, sessionID: String) {
        callbacks(for: sessionID)?.onUpdate?(text)
    }

    public func audioLevel(_ level: Float, sessionID: String) {
        callbacks(for: sessionID)?.onLevel?(level)
    }

    public func modelProgress(_ status: String) {
        onProgress?(status)
    }

    public func captureReady(_ inputIsBluetooth: Bool, sessionID: String) {
        callbacks(for: sessionID)?.onCaptureReady?(inputIsBluetooth)
    }
}

/// Handles cancellation both before and after continuation installation.
final class ReplyGate<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    private var completed = false
    private let onCancel: () -> Void
    init(onCancel: @escaping () -> Void) { self.onCancel = onCancel }
    var isPending: Bool { lock.lock(); defer { lock.unlock() }; return !completed }
    func install(_ value: CheckedContinuation<T?, Never>) {
        lock.lock()
        if completed { lock.unlock(); value.resume(returning: nil); return }
        continuation = value
        lock.unlock()
    }
    func finish(_ value: T?) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        let reply = continuation
        continuation = nil
        lock.unlock()
        reply?.resume(returning: value)
    }
    func cancel() {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        let reply = continuation
        continuation = nil
        let action = onCancel
        lock.unlock()
        action()
        reply?.resume(returning: nil)
    }
}

/// NSXPCConnection retains its exported object. Forward weakly so the client can deinit.
final class WeakDaemonCallbacks: NSObject, AimeDaemonClientXPC {
    private weak var client: DaemonClient?
    init(_ client: DaemonClient) { self.client = client }
    func transcriptUpdate(_ text: String, sessionID: String) { client?.transcriptUpdate(text, sessionID: sessionID) }
    func audioLevel(_ level: Float, sessionID: String) { client?.audioLevel(level, sessionID: sessionID) }
    func modelProgress(_ status: String) { client?.modelProgress(status) }
    func captureReady(_ inputIsBluetooth: Bool, sessionID: String) { client?.captureReady(inputIsBluetooth, sessionID: sessionID) }
}
